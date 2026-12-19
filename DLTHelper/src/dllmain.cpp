// DLTHelper: a small UE4SS C++ mod that gives the DLT Lua mods what Lua can't do itself: read and write ANY
// property of a UObject as Unreal's own text form (FProperty::ExportTextItem / ImportText). That covers
// FInstancedStruct (an item's CustomStruct contents), nested structs, arrays, maps, soft pointers... everything
// the engine itself can save to text. Lua then sends that text to the other players like any other data.
//
// Lua (globals, in every Lua state UE4SS runs for a mod: main, async and the game-thread hook state):
//   DLTH_Version()                          -> integer
//   DLTH_Export(objAddress, "PropName")     -> string | nil, error
//   DLTH_Import(objAddress, "PropName", s)  -> true | nil, error
// objAddress is obj:GetAddress(). Call both on the game thread (inside ExecuteInGameThread / hooks).

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <Windows.h>
#include <winhttp.h>
#include <atomic>
#include <string>
#include <string_view>
#include <thread>
#include "webhook.h"

#include <Mod/CppUserModBase.hpp>
#include <LuaMadeSimple/LuaMadeSimple.hpp>
#include <DynamicOutput/DynamicOutput.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/CoreUObject/UObject/UnrealType.hpp>
#include <Unreal/Core/Containers/FString.hpp>

using namespace RC;
using namespace RC::Unreal;

namespace
{
    constexpr int64_t DLTH_VERSION = 3; // 2: DLTH_KeyDown, 3: DLTH_Report

    std::wstring widen(std::string_view s)
    {
        if (s.empty()) return {};
        const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
        std::wstring out(static_cast<size_t>(n), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n);
        return out;
    }

    std::string narrow(const wchar_t* s)
    {
        if (!s || !*s) return {};
        const int n = WideCharToMultiByte(CP_UTF8, 0, s, -1, nullptr, 0, nullptr, nullptr);
        std::string out(static_cast<size_t>(n > 0 ? n - 1 : 0), '\0');
        if (n > 1) WideCharToMultiByte(CP_UTF8, 0, s, -1, out.data(), n, nullptr, nullptr);
        return out;
    }

    // a live UObject at that address, or nullptr (never trust a raw number from Lua)
    UObject* object_at(int64_t address)
    {
        auto* raw = reinterpret_cast<void*>(address);
        if (!raw || !UObject::IsReal(raw)) return nullptr;
        return static_cast<UObject*>(raw);
    }

    int push_error(const LuaMadeSimple::Lua& lua, const std::string& why)
    {
        lua.set_nil();
        lua.set_string(why);
        return 2;
    }

    // Lua: DLTH_Export(address, propName) -> text
    int lua_export(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 2 || !lua.is_integer()) return push_error(lua, "usage: DLTH_Export(address, propName)");
        const int64_t address = lua.get_integer();
        if (!lua.is_string()) return push_error(lua, "propName must be a string");
        const std::wstring name = widen(lua.get_string());

        UObject* obj = object_at(address);
        if (!obj) return push_error(lua, "no live object at that address");
        FProperty* prop = obj->GetPropertyByNameInChain(name.c_str());
        if (!prop) return push_error(lua, "no such property");

        FString text;
        prop->ExportTextItem_InContainer(text, obj, nullptr, obj, 0 /*PPF_None*/, nullptr);
        lua.set_string(narrow(*text));
        return 1;
    }

    // Lua: DLTH_Import(address, propName, text) -> true
    int lua_import(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 3 || !lua.is_integer()) return push_error(lua, "usage: DLTH_Import(address, propName, text)");
        const int64_t address = lua.get_integer();
        if (!lua.is_string()) return push_error(lua, "propName must be a string");
        const std::wstring name = widen(lua.get_string());
        if (!lua.is_string()) return push_error(lua, "text must be a string");
        const std::wstring text = widen(lua.get_string());

        UObject* obj = object_at(address);
        if (!obj) return push_error(lua, "no live object at that address");
        FProperty* prop = obj->GetPropertyByNameInChain(name.c_str());
        if (!prop) return push_error(lua, "no such property");

        const TCHAR* end = prop->ImportText_InContainer(text.c_str(), obj, obj, 0 /*PPF_None*/, nullptr);
        if (!end) return push_error(lua, "the game refused that text");
        lua.set_bool(true);
        return 1;
    }

    int lua_version(const LuaMadeSimple::Lua& lua)
    {
        lua.set_integer(DLTH_VERSION);
        return 1;
    }

    // Lua: DLTH_KeyDown(vk) -> bool. True only while that key is held AND this game's window is the foreground
    // window (two game copies on one PC must not both react). Works while a UI text box has focus, when the game's
    // own input (IsInputKeyDown) sees nothing.
    int lua_keydown(const LuaMadeSimple::Lua& lua)
    {
        if (!lua.is_integer()) { lua.set_bool(false); return 1; }
        const int vk = static_cast<int>(lua.get_integer());
        bool down = false;
        HWND fg = GetForegroundWindow();
        DWORD pid = 0;
        if (fg) GetWindowThreadProcessId(fg, &pid);
        if (pid == GetCurrentProcessId()) down = (GetAsyncKeyState(vk) & 0x8000) != 0;
        lua.set_bool(down);
        return 1;
    }

    // ---------------------------------------------------------------- bug reports (Discord webhook)
    // The webhook URL is stored XOR-ed (webhook.h, generated from the local .env) and only decoded in memory while
    // sending. Limits: one report per 60 s and 5 per game session, so a script can't use the mod to spam it.
    std::atomic<int> g_report_state{0}; // 0 idle, 1 sending, 2 ok, 3 failed
    std::atomic<int> g_report_code{0};
    std::atomic<int> g_report_count{0};
    std::atomic<long long> g_report_last{0};

    std::wstring webhook_path()
    {
        std::string url(WH_LEN, '\0');
        for (unsigned i = 0; i < WH_LEN; ++i) url[i] = static_cast<char>(WH_ENC[i] ^ WH_KEY[i]);
        const std::string host = "https://discord.com";
        std::wstring path = widen(url.substr(host.size()));
        SecureZeroMemory(url.data(), url.size());
        return path;
    }

    void send_report(std::string payload_json, std::string log_text)
    {
        const std::string boundary = "----DLTReport7f3a9c2e1b";
        std::string body;
        body += "--" + boundary + "\r\nContent-Disposition: form-data; name=\"payload_json\"\r\nContent-Type: application/json\r\n\r\n";
        body += payload_json + "\r\n";
        if (!log_text.empty())
        {
            body += "--" + boundary + "\r\nContent-Disposition: form-data; name=\"files[0]\"; filename=\"UE4SS.log.txt\"\r\nContent-Type: text/plain\r\n\r\n";
            body += log_text + "\r\n";
        }
        body += "--" + boundary + "--\r\n";

        int code = 0;
        HINTERNET s = WinHttpOpen(L"DLTHelper/3", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
        HINTERNET c = s ? WinHttpConnect(s, L"discord.com", INTERNET_DEFAULT_HTTPS_PORT, 0) : nullptr;
        std::wstring path = webhook_path();
        HINTERNET r = c ? WinHttpOpenRequest(c, L"POST", path.c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE) : nullptr;
        SecureZeroMemory(path.data(), path.size() * sizeof(wchar_t));
        if (r)
        {
            WinHttpSetTimeouts(r, 10000, 10000, 20000, 20000);
            const std::wstring headers = widen("Content-Type: multipart/form-data; boundary=" + boundary);
            if (WinHttpSendRequest(r, headers.c_str(), static_cast<DWORD>(-1), body.data(), static_cast<DWORD>(body.size()), static_cast<DWORD>(body.size()), 0)
                && WinHttpReceiveResponse(r, nullptr))
            {
                DWORD status = 0, len = sizeof(status);
                WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status, &len, WINHTTP_NO_HEADER_INDEX);
                code = static_cast<int>(status);
            }
            else code = -static_cast<int>(GetLastError());
        }
        if (r) WinHttpCloseHandle(r);
        if (c) WinHttpCloseHandle(c);
        if (s) WinHttpCloseHandle(s);
        g_report_code = code;
        g_report_state = (code >= 200 && code < 300) ? 2 : 3;
    }

    // Lua: DLTH_Report(payloadJson, logText) -> true | nil, why
    int lua_report(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 1 || !lua.is_string()) return push_error(lua, "usage: DLTH_Report(payloadJson, logText)");
        std::string payload{lua.get_string()};
        std::string log_text;
        if (lua.get_stack_size() >= 1 && lua.is_string()) log_text = std::string{lua.get_string()};
        if (payload.size() > 8000) return push_error(lua, "report too long");
        if (log_text.size() > 200000) log_text = log_text.substr(log_text.size() - 200000);
        if (g_report_state == 1) return push_error(lua, "a report is already sending");
        const long long now = static_cast<long long>(GetTickCount64() / 1000);
        if (g_report_count >= 5) return push_error(lua, "report limit reached for this session (restart the game)");
        if (g_report_last != 0 && now - g_report_last < 60) return push_error(lua, "wait a minute before sending another report");
        g_report_last = now;
        ++g_report_count;
        g_report_state = 1;
        g_report_code = 0;
        std::thread(send_report, std::move(payload), std::move(log_text)).detach();
        lua.set_bool(true);
        return 1;
    }

    // Lua: DLTH_ReportStatus() -> "idle" | "sending" | "ok" | "error <code>"
    int lua_report_status(const LuaMadeSimple::Lua& lua)
    {
        const int st = g_report_state;
        if (st == 0) lua.set_string("idle");
        else if (st == 1) lua.set_string("sending");
        else if (st == 2) lua.set_string("ok");
        else lua.set_string("error " + std::to_string(g_report_code.load()));
        return 1;
    }

    void register_into(LuaMadeSimple::Lua* lua)
    {
        if (!lua) return;
        lua->register_function("DLTH_Report", lua_report);
        lua->register_function("DLTH_ReportStatus", lua_report_status);
        lua->register_function("DLTH_Version", lua_version);
        lua->register_function("DLTH_Export", lua_export);
        lua->register_function("DLTH_Import", lua_import);
        lua->register_function("DLTH_KeyDown", lua_keydown);
    }
} // namespace

class DLTHelper : public CppUserModBase
{
  public:
    DLTHelper() : CppUserModBase()
    {
        ModName = STR("DLTHelper");
        ModVersion = STR("1.0");
        ModDescription = STR("Property text export/import for the DLT Lua mods");
        ModAuthors = STR("3rr0r");
    }

    ~DLTHelper() override = default;

    // every Lua mod that starts gets the functions (the DLT mods check DLTH_Version before using them)
    auto on_lua_start(StringViewType mod_name,
                      LuaMadeSimple::Lua& lua,
                      LuaMadeSimple::Lua& main_lua,
                      LuaMadeSimple::Lua& async_lua,
                      LuaMadeSimple::Lua* hook_lua) -> void override
    {
        register_into(&lua);
        register_into(&main_lua);
        register_into(&async_lua);
        register_into(hook_lua);
        Output::send<LogLevel::Verbose>(STR("[DLTHelper] functions registered for {}\n"), mod_name);
    }
};

#define DLTHELPER_API __declspec(dllexport)
extern "C"
{
    DLTHELPER_API CppUserModBase* start_mod()
    {
        return new DLTHelper();
    }

    DLTHELPER_API void uninstall_mod(CppUserModBase* mod)
    {
        delete mod;
    }
}
