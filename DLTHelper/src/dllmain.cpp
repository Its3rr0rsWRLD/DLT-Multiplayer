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
#include <cstdint>
#include <cstring>
#include <array>
#include <map>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>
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
    constexpr int64_t DLTH_VERSION = 6; // 2: DLTH_KeyDown, 3: DLTH_Report, 4: DLTH_SteamJoin + DLTH_Fetch, 5: DLTH_Download + DLTH_Restart,
                                        // 6: DLTH_Snapshot + DLTH_ImportMany + DLTH_Block + DLTH_UnblockAll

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

    // ---------------------------------------------------------------- automatic sync (v6)
    // A property set travels as one string: records separated by \x1E, name and value by \x1F.
    constexpr char REC = '\x1E', SEP = '\x1F';

    // a property of a game (Blueprint, /Game/) class that can be compared and copied between two machines:
    // no top-level object pointers (addresses differ per machine), no delegates, no ubergraph frame
    // (the class owning it is checked by the callers: they only walk the object's /Game/ classes, see game_props)
    bool syncable(FProperty* p)
    {
        if (!p) return false;
        if (p->IsA<FObjectPropertyBase>() || p->IsA<FDelegateProperty>() || p->IsA<FMulticastDelegateProperty>()) return false;
        const std::wstring name = p->GetName();
        return name != L"UberGraphFrame";
    }

    // the syncable properties declared by the object's game (Blueprint, /Game/) classes, base class first
    // own_only: just the object's own class (GameManager_C derives from the PLAYER character Blueprint: its parent's
    // fields - hotbar, FOV, input - belong to each player and must never be copied)
    std::vector<FProperty*> game_props(UObject* obj, bool own_only = false)
    {
        std::vector<UStruct*> chain;
        for (UStruct* s = obj->GetClassPrivate(); s; s = s->GetSuperStruct())
        {
            const std::wstring path = s->GetPathName();
            if (path.rfind(L"/Game/", 0) != 0) break; // native engine classes from here on
            chain.push_back(s);
            if (own_only) break;
        }
        std::vector<FProperty*> out;
        for (auto it = chain.rbegin(); it != chain.rend(); ++it)
            for (FProperty* p : (*it)->ForEachProperty())
                if (syncable(p)) out.push_back(p);
        return out;
    }
    bool is_game_prop(UObject* obj, FProperty* p, bool own_only)
    {
        for (FProperty* q : game_props(obj, own_only)) if (q == p) return true;
        return false;
    }

    uint64_t fnv(const std::wstring& s)
    {
        uint64_t h = 1469598103934665603ull;
        for (wchar_t c : s) { h ^= static_cast<uint16_t>(c); h *= 1099511628211ull; }
        return h;
    }

    std::string hex64(uint64_t v) { char b[17]; snprintf(b, sizeof b, "%016llx", static_cast<unsigned long long>(v)); return b; }

    // Lua: DLTH_Snapshot(address, mode) -> string. mode "hash": name\x1Fhash per property, "text": name\x1Ftext,
    // "names": name\x1Ftype. Only syncable() properties (see above), in declaration order.
    int lua_snapshot(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 1 || !lua.is_integer()) return push_error(lua, "usage: DLTH_Snapshot(address, mode)");
        const int64_t address = lua.get_integer();
        std::string mode = "hash";
        if (lua.get_stack_size() >= 1 && lua.is_string()) mode = std::string(lua.get_string());
        bool own_only = false;
        if (mode.size() > 4 && mode.compare(mode.size() - 4, 4, ":own") == 0) { own_only = true; mode.resize(mode.size() - 4); }
        // optional third argument: only these fields ("A,B,C")
        std::string only;
        if (lua.get_stack_size() >= 1 && lua.is_string()) only = "," + std::string(lua.get_string()) + ",";
        UObject* obj = object_at(address);
        if (!obj) return push_error(lua, "no live object at that address");
        std::string out;
        for (FProperty* p : game_props(obj, own_only))
        {
            if (!only.empty() && only.find("," + narrow(p->GetName().c_str()) + ",") == std::string::npos) continue;
            if (!out.empty()) out += REC;
            out += narrow(p->GetName().c_str());
            out += SEP;
            if (mode == "names") { out += narrow(p->GetClass().GetName().c_str()); continue; }
            FString text;
            p->ExportTextItem_InContainer(text, obj, nullptr, obj, 0 /*PPF_None*/, nullptr);
            if (mode == "text") out += narrow(*text);
            else out += hex64(fnv(*text));
        }
        lua.set_string(out);
        return 1;
    }

    // Lua: DLTH_ImportMany(address, payload) -> written, failed ("name,name" of the refused ones)
    int lua_import_many(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 2 || !lua.is_integer()) return push_error(lua, "usage: DLTH_ImportMany(address, payload)");
        const int64_t address = lua.get_integer();
        if (!lua.is_string()) return push_error(lua, "payload must be a string");
        const std::string payload(lua.get_string());
        bool own_only = false;
        if (lua.get_stack_size() >= 1 && lua.is_bool()) own_only = lua.get_bool();
        UObject* obj = object_at(address);
        if (!obj) return push_error(lua, "no live object at that address");
        long long written = 0;
        std::string failed;
        size_t i = 0;
        while (i < payload.size())
        {
            size_t end = payload.find(REC, i);
            if (end == std::string::npos) end = payload.size();
            const size_t sep = payload.find(SEP, i);
            if (sep != std::string::npos && sep < end)
            {
                const std::wstring name = widen(std::string_view(payload).substr(i, sep - i));
                const std::wstring text = widen(std::string_view(payload).substr(sep + 1, end - sep - 1));
                FProperty* p = obj->GetPropertyByNameInChain(name.c_str());
                bool ok = false;
                if (p && is_game_prop(obj, p, own_only)) ok = p->ImportText_InContainer(text.c_str(), obj, obj, 0 /*PPF_None*/, nullptr) != nullptr;
                if (ok) ++written;
                else { if (!failed.empty()) failed += ','; failed += narrow(name.c_str()); }
            }
            i = end + 1;
        }
        lua.set_integer(written);
        lua.set_string(failed);
        return 2;
    }

    // ---------------------------------------------------------------- switching a game function off (v6)
    // UE4SS Lua hooks run when a Blueprint function returns, so Lua can't stop one. Here the function's own compiled
    // code is changed: its first bytes become "return nothing, end of script" (EX_Return 0x04, EX_Nothing 0x0B,
    // EX_EndOfScript 0x53), so it does nothing however it is called (timer, event, another Blueprint). Only functions
    // whose code already ENDS with exactly those bytes are touched (a void function; this also proves the opcode
    // values for this engine build). Restoring puts the original first bytes back.
    struct Patch { std::array<uint8_t, 3> orig; };
    std::map<UFunction*, Patch> g_patches;
    std::mutex g_patch_mx;
    constexpr std::array<uint8_t, 3> STUB = { 0x04, 0x0B, 0x53 };

    std::string block_fn(const std::wstring& path, bool on)
    {
        auto* fn = static_cast<UFunction*>(UObjectGlobals::StaticFindObject(nullptr, nullptr, path.c_str()));
        if (!fn || !fn->IsA<UFunction>()) return "not found";
        std::lock_guard<std::mutex> lk(g_patch_mx);
        auto it = g_patches.find(fn);
        auto& script = fn->GetScript();
        const int n = script.Num();
        uint8_t* code = script.GetData();
        if (!on)
        {
            if (it == g_patches.end()) return "not blocked";
            if (code && n >= 3) std::memcpy(code, it->second.orig.data(), 3);
            g_patches.erase(it);
            return "restored";
        }
        if (it != g_patches.end()) return "already blocked";
        if (fn->HasAnyFunctionFlags(FUNC_Native)) return "native";
        if (!code || n < 6) return "too short";
        if (code[n - 3] != STUB[0] || code[n - 2] != STUB[1] || code[n - 1] != STUB[2])
        {
            char b[64]; snprintf(b, sizeof b, "unsafe ending %02X %02X %02X", code[n - 3], code[n - 2], code[n - 1]);
            return b;
        }
        Patch p{};
        std::memcpy(p.orig.data(), code, 3);
        std::memcpy(code, STUB.data(), 3);
        g_patches.emplace(fn, p);
        return "blocked";
    }

    // Lua: DLTH_Block("/Game/...Class_C:Function", on) -> status string
    int lua_block(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 2 || !lua.is_string()) return push_error(lua, "usage: DLTH_Block(path, on)");
        const std::wstring path = widen(lua.get_string());
        if (!lua.is_bool()) return push_error(lua, "on must be true/false");
        const bool on = lua.get_bool();
        lua.set_string(block_fn(path, on));
        return 1;
    }

    // Lua: DLTH_UnblockAll() -> count restored
    int lua_unblock_all(const LuaMadeSimple::Lua& lua)
    {
        std::lock_guard<std::mutex> lk(g_patch_mx);
        long long n = 0;
        for (auto& [fn, p] : g_patches)
        {
            if (!UObject::IsReal(fn)) continue;
            auto& script = fn->GetScript();
            if (script.GetData() && script.Num() >= 3) { std::memcpy(script.GetData(), p.orig.data(), 3); ++n; }
        }
        g_patches.clear();
        lua.set_integer(n);
        return 1;
    }

    // Lua: DLTH_Now() -> milliseconds (wall clock, QueryPerformanceCounter, sub-millisecond). Lua's os.clock (the C
    // runtime's clock(), elapsed time on Windows) only counts whole milliseconds.
    int lua_now(const LuaMadeSimple::Lua& lua)
    {
        static LARGE_INTEGER freq = [] { LARGE_INTEGER f; QueryPerformanceFrequency(&f); return f; }();
        LARGE_INTEGER t;
        QueryPerformanceCounter(&t);
        lua.set_number(static_cast<double>(t.QuadPart) * 1000.0 / static_cast<double>(freq.QuadPart));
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

    // ---------------------------------------------------------------- Steam "Join game" while the game runs
    // SteamCore only exposes these as Blueprint delegates, which UE4SS Lua can't hook, so a friend's "Join game"
    // did nothing unless the game was started by it (+connect_lobby). Register the two Steam callbacks ourselves
    // through steam_api64.dll (already loaded by the game; its SteamAPI_RunCallbacks runs them).
    // Layout and declaration order match Valve's CCallbackBase (steam_api_common.h).
    class SteamCallbackBase
    {
      public:
        virtual void Run(void* param) = 0;
        virtual void Run(void* param, bool io_failure, uint64_t call) = 0;
        virtual int GetCallbackSizeBytes() = 0;
        uint8_t flags = 0;
        int id = 0;
    };

    std::mutex g_join_mx;
    std::string g_join_lobby; // pending lobby id (decimal), consumed by DLTH_SteamJoin

    void set_join(uint64_t lobby)
    {
        if (!lobby) return;
        std::lock_guard lk(g_join_mx);
        g_join_lobby = std::to_string(lobby);
    }

#pragma pack(push, 8)
    struct GameLobbyJoinRequested { uint64_t lobby; uint64_t friend_id; };          // k_iCallback 333
    struct GameRichPresenceJoinRequested { uint64_t friend_id; char connect[256]; }; // k_iCallback 337
#pragma pack(pop)

    class LobbyJoinCb final : public SteamCallbackBase
    {
      public:
        void Run(void* p) override { if (p) set_join(static_cast<GameLobbyJoinRequested*>(p)->lobby); }
        void Run(void* p, bool, uint64_t) override { Run(p); }
        int GetCallbackSizeBytes() override { return sizeof(GameLobbyJoinRequested); }
    };
    class RichJoinCb final : public SteamCallbackBase
    {
      public:
        void Run(void* p) override
        {
            if (!p) return;
            auto* d = static_cast<GameRichPresenceJoinRequested*>(p);
            std::string c(d->connect, strnlen(d->connect, sizeof(d->connect)));
            auto at = c.find("+connect_lobby");
            if (at == std::string::npos) return;
            set_join(_strtoui64(c.c_str() + at + 14, nullptr, 10));
        }
        void Run(void* p, bool, uint64_t) override { Run(p); }
        int GetCallbackSizeBytes() override { return sizeof(GameRichPresenceJoinRequested); }
    };
    LobbyJoinCb g_lobby_cb;
    RichJoinCb g_rich_cb;
    std::atomic<int> g_steam_state{0}; // 0 not tried, 1 registered, -1 steam_api64.dll missing

    void register_steam_callbacks()
    {
        if (g_steam_state != 0) return;
        HMODULE steam = GetModuleHandleW(L"steam_api64.dll");
        using RegisterFn = void(__cdecl*)(SteamCallbackBase*, int);
        auto reg = steam ? reinterpret_cast<RegisterFn>(GetProcAddress(steam, "SteamAPI_RegisterCallback")) : nullptr;
        if (!reg) { g_steam_state = -1; return; }
        g_lobby_cb.id = 333;
        g_rich_cb.id = 337;
        reg(&g_lobby_cb, 333);
        reg(&g_rich_cb, 337);
        g_steam_state = 1;
        Output::send<LogLevel::Verbose>(STR("[DLTHelper] Steam join callbacks registered\n"));
    }

    // ---------------------------------------------------------------- Steam P2P straight from C++ (v7, opt-in)
    // SteamCore hands a packet to Lua as one table entry per byte (and takes one the same way), so a 60 KB sync
    // packet costs 60,000 UE4SS calls on the game thread. These call ISteamNetworking (legacy P2P, the same channels
    // and send types SteamCore uses) through steam_api64.dll's flat API and move whole strings. The bytes on the
    // wire are identical, so a player on this path and one on SteamCore's still talk normally.
    using GetNetFn = void*(__cdecl*)();
    using AvailFn = bool(__cdecl*)(void*, uint32_t*, int);
    using ReadFn = bool(__cdecl*)(void*, void*, uint32_t, uint32_t*, uint64_t*, int);
    using SendFn = bool(__cdecl*)(void*, uint64_t, const void*, uint32_t, int, int);
    struct P2PApi { GetNetFn get = nullptr; AvailFn avail = nullptr; ReadFn read = nullptr; SendFn send = nullptr; int state = 0; } g_p2p;

    void* p2p_net()
    {
        if (g_p2p.state == 0)
        {
            HMODULE s = GetModuleHandleW(L"steam_api64.dll");
            if (s)
            {
                g_p2p.get = reinterpret_cast<GetNetFn>(GetProcAddress(s, "SteamAPI_SteamNetworking_v006"));
                g_p2p.avail = reinterpret_cast<AvailFn>(GetProcAddress(s, "SteamAPI_ISteamNetworking_IsP2PPacketAvailable"));
                g_p2p.read = reinterpret_cast<ReadFn>(GetProcAddress(s, "SteamAPI_ISteamNetworking_ReadP2PPacket"));
                g_p2p.send = reinterpret_cast<SendFn>(GetProcAddress(s, "SteamAPI_ISteamNetworking_SendP2PPacket"));
            }
            g_p2p.state = (g_p2p.get && g_p2p.avail && g_p2p.read && g_p2p.send) ? 1 : -1;
        }
        if (g_p2p.state != 1) return nullptr;
        return g_p2p.get(); // the interface pointer (null until Steam is initialised)
    }

    // Lua: DLTH_P2PRead(channel) -> peer (SteamID64 string), data | nil (nothing waiting)
    int lua_p2p_read(const LuaMadeSimple::Lua& lua)
    {
        if (!lua.is_integer()) { lua.set_nil(); return 1; }
        const int ch = static_cast<int>(lua.get_integer());
        void* net = p2p_net();
        uint32_t size = 0;
        if (!net || !g_p2p.avail(net, &size, ch) || size == 0) { lua.set_nil(); return 1; }
        std::string buf(size, '\0');
        uint32_t got = 0;
        uint64_t from = 0;
        if (!g_p2p.read(net, buf.data(), size, &got, &from, ch)) { lua.set_nil(); return 1; }
        buf.resize(got);
        lua.set_string(std::to_string(from));
        lua.set_string(buf);
        return 2;
    }

    // Lua: DLTH_P2PSend(peer, data, sendType, channel) -> bool   (sendType: 2 reliable, 1 unreliable no-delay)
    int lua_p2p_send(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 4 || !lua.is_string()) { lua.set_bool(false); return 1; }
        const std::string peer(lua.get_string());
        if (!lua.is_string()) { lua.set_bool(false); return 1; }
        const std::string data(lua.get_string());
        if (!lua.is_integer()) { lua.set_bool(false); return 1; }
        const int type = static_cast<int>(lua.get_integer());
        if (!lua.is_integer()) { lua.set_bool(false); return 1; }
        const int ch = static_cast<int>(lua.get_integer());
        void* net = p2p_net();
        uint64_t id = 0;
        try { id = std::stoull(peer); } catch (...) { id = 0; }
        if (!net || id == 0) { lua.set_bool(false); return 1; }
        lua.set_bool(g_p2p.send(net, id, data.data(), static_cast<uint32_t>(data.size()), type, ch));
        return 1;
    }

    // Lua: DLTH_SteamJoin() -> lobbyId string | nil (each request is returned once)
    //      DLTH_SteamJoin("state") -> "registered" | "no steam"
    int lua_steam_join(const LuaMadeSimple::Lua& lua)
    {
        register_steam_callbacks();
        if (lua.get_stack_size() >= 1 && lua.is_string())
        {
            (void)lua.get_string();
            lua.set_string(g_steam_state == 1 ? "registered" : "no steam");
            return 1;
        }
        std::string id;
        {
            std::lock_guard lk(g_join_mx);
            id.swap(g_join_lobby);
        }
        if (id.empty()) lua.set_nil(); else lua.set_string(id);
        return 1;
    }

    // ---------------------------------------------------------------- update check (GitHub releases)
    // Only GET requests to api.github.com, so a script can't use the helper to reach anything else.
    struct Fetch { int state = 1; int code = 0; std::string body; }; // state 1 pending, 2 done
    std::mutex g_fetch_mx;
    std::map<int, Fetch> g_fetches;
    int g_fetch_next = 1;

    void do_fetch(int slot, std::wstring path)
    {
        int code = 0;
        std::string body;
        HINTERNET s = WinHttpOpen(L"DLTHelper/4 (DLT mods update check)", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
        HINTERNET c = s ? WinHttpConnect(s, L"api.github.com", INTERNET_DEFAULT_HTTPS_PORT, 0) : nullptr;
        HINTERNET r = c ? WinHttpOpenRequest(c, L"GET", path.c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE) : nullptr;
        if (r)
        {
            WinHttpSetTimeouts(r, 8000, 8000, 10000, 10000);
            const wchar_t* hdr = L"Accept: application/vnd.github+json\r\n";
            if (WinHttpSendRequest(r, hdr, static_cast<DWORD>(-1), WINHTTP_NO_REQUEST_DATA, 0, 0, 0) && WinHttpReceiveResponse(r, nullptr))
            {
                DWORD status = 0, len = sizeof(status);
                WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status, &len, WINHTTP_NO_HEADER_INDEX);
                code = static_cast<int>(status);
                DWORD avail = 0;
                while (WinHttpQueryDataAvailable(r, &avail) && avail > 0 && body.size() < 262144)
                {
                    std::string chunk(avail, '\0');
                    DWORD got = 0;
                    if (!WinHttpReadData(r, chunk.data(), avail, &got) || got == 0) break;
                    body.append(chunk.data(), got);
                }
            }
            else code = -static_cast<int>(GetLastError());
        }
        if (r) WinHttpCloseHandle(r);
        if (c) WinHttpCloseHandle(c);
        if (s) WinHttpCloseHandle(s);
        std::lock_guard lk(g_fetch_mx);
        auto& f = g_fetches[slot];
        f.state = 2;
        f.code = code;
        f.body = std::move(body);
    }

    // Lua: DLTH_Fetch("/repos/owner/repo/releases/latest") -> slot | nil, why
    int lua_fetch(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 1 || !lua.is_string()) return push_error(lua, "usage: DLTH_Fetch(apiPath)");
        std::string path{lua.get_string()};
        if (path.empty() || path[0] != '/' || path.size() > 200 || path.find_first_of(" \r\n\\") != std::string::npos) return push_error(lua, "bad path");
        int slot;
        {
            std::lock_guard lk(g_fetch_mx);
            if (g_fetches.size() >= 16) return push_error(lua, "too many requests");
            slot = g_fetch_next++;
            g_fetches[slot] = Fetch{};
        }
        std::thread(do_fetch, slot, widen(path)).detach();
        lua.set_integer(slot);
        return 1;
    }

    // Lua: DLTH_FetchResult(slot) -> nil while pending | statusCode, body (the slot is freed)
    int lua_fetch_result(const LuaMadeSimple::Lua& lua)
    {
        if (!lua.is_integer()) { lua.set_nil(); return 1; }
        const int slot = static_cast<int>(lua.get_integer());
        std::lock_guard lk(g_fetch_mx);
        auto it = g_fetches.find(slot);
        if (it == g_fetches.end()) { lua.set_integer(-1); lua.set_string(""); return 2; }
        if (it->second.state != 2) { lua.set_nil(); return 1; }
        lua.set_integer(it->second.code);
        lua.set_string(it->second.body);
        g_fetches.erase(it);
        return 2;
    }

    // ---------------------------------------------------------------- in-game mod updates (v5)
    // DLTH_Download(repo, assetId, fileName, size) -> slot | nil, why
    //   Downloads one release asset of the DLT mod repos (api.github.com/repos/Its3rr0rsWRLD/DLT-<x>/releases/assets/<id>,
    //   GitHub redirects it to its download host) into <game>\Mods\<fileName>.part, checks the size and the .dltmod
    //   trailer, then replaces <game>\Mods\<fileName>. Only "DLT-<letters>.dltmod" names, only that GitHub account.
    // DLTH_DownloadResult(slot) -> nil while running | ok (bool), message
    // DLTH_Restart() -> true | nil, why: starts this game exe again with the same command line (the new process's
    //   DLT Loader waits for this one to exit before it installs the new files); Lua then quits the game.
    struct Download { int state = 1; bool ok = false; std::string msg; };
    std::mutex g_dl_mx;
    std::map<int, Download> g_dls;
    int g_dl_next = 1;

    std::wstring game_root()
    {
        wchar_t exe[MAX_PATH * 2]{};
        GetModuleFileNameW(nullptr, exe, MAX_PATH * 2);
        std::wstring p = exe; // ...\Drug Lord Tycoon\DrugLordTycoon\Binaries\Win64\X.exe
        for (int i = 0; i < 4; ++i)
        {
            const auto k = p.find_last_of(L"\\/");
            if (k == std::wstring::npos) return {};
            p.resize(k);
        }
        return p;
    }

    bool ok_name(const std::string& s, const char* prefix, const char* suffix)
    {
        const size_t lp = strlen(prefix), ls = strlen(suffix);
        if (s.size() <= lp + ls || s.size() > 64 || s.compare(0, lp, prefix) != 0 || s.compare(s.size() - ls, ls, suffix) != 0) return false;
        for (size_t i = lp; i < s.size() - ls; ++i) if (!isalpha(static_cast<unsigned char>(s[i]))) return false;
        return true;
    }

    void do_download(int slot, std::wstring path, std::wstring file, int64_t want)
    {
        bool ok = false;
        std::string msg;
        const std::wstring root = game_root();
        const std::wstring dst = root + L"\\Mods\\" + file, part = dst + L".part";
        HINTERNET s = WinHttpOpen(L"DLTHelper/5 (DLT mods update)", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
        HINTERNET c = s ? WinHttpConnect(s, L"api.github.com", INTERNET_DEFAULT_HTTPS_PORT, 0) : nullptr;
        HINTERNET r = c ? WinHttpOpenRequest(c, L"GET", path.c_str(), nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE) : nullptr;
        HANDLE f = INVALID_HANDLE_VALUE;
        if (root.empty()) msg = "game folder not found";
        else if (!r) msg = "could not reach GitHub";
        else
        {
            WinHttpSetTimeouts(r, 10000, 10000, 20000, 30000);
            const wchar_t* hdr = L"Accept: application/octet-stream\r\n"; // the asset itself (302 to GitHub's download host)
            if (WinHttpSendRequest(r, hdr, static_cast<DWORD>(-1), WINHTTP_NO_REQUEST_DATA, 0, 0, 0) && WinHttpReceiveResponse(r, nullptr))
            {
                DWORD status = 0, len = sizeof(status);
                WinHttpQueryHeaders(r, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, WINHTTP_HEADER_NAME_BY_INDEX, &status, &len, WINHTTP_NO_HEADER_INDEX);
                if (status != 200) msg = "GitHub answered " + std::to_string(status);
                else
                {
                    f = CreateFileW(part.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
                    if (f == INVALID_HANDLE_VALUE) msg = "could not write to the Mods folder";
                    else
                    {
                        int64_t got = 0;
                        std::string tail;
                        DWORD avail = 0;
                        bool bad = false;
                        while (WinHttpQueryDataAvailable(r, &avail) && avail > 0)
                        {
                            std::string chunk(avail, '\0');
                            DWORD n = 0;
                            if (!WinHttpReadData(r, chunk.data(), avail, &n) || n == 0) break;
                            DWORD w = 0;
                            if (!WriteFile(f, chunk.data(), n, &w, nullptr) || w != n) { bad = true; msg = "disk write failed"; break; }
                            got += n;
                            tail.append(chunk.data(), n);
                            if (tail.size() > 64) tail.erase(0, tail.size() - 64);
                            if (got > 96ll * 1024 * 1024) { bad = true; msg = "file too big"; break; }
                        }
                        CloseHandle(f);
                        f = INVALID_HANDLE_VALUE;
                        if (!bad && want > 0 && got != want) { bad = true; msg = "download incomplete (" + std::to_string(got) + " of " + std::to_string(want) + " bytes)"; }
                        if (!bad && tail.find("DLTMOD01") == std::string::npos) { bad = true; msg = "not a DLT mod file"; }
                        if (!bad)
                        {
                            if (MoveFileExW(part.c_str(), dst.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) { ok = true; msg = "installed"; }
                            else msg = "could not replace the old file (" + std::to_string(GetLastError()) + ")";
                        }
                        if (!ok) DeleteFileW(part.c_str());
                    }
                }
            }
            else msg = "download failed (" + std::to_string(GetLastError()) + ")";
        }
        if (r) WinHttpCloseHandle(r);
        if (c) WinHttpCloseHandle(c);
        if (s) WinHttpCloseHandle(s);
        std::lock_guard lk(g_dl_mx);
        auto& d = g_dls[slot];
        d.state = 2;
        d.ok = ok;
        d.msg = msg;
    }

    int lua_download(const LuaMadeSimple::Lua& lua)
    {
        if (lua.get_stack_size() < 4) return push_error(lua, "usage: DLTH_Download(repo, assetId, fileName, size)");
        if (!lua.is_string()) return push_error(lua, "repo must be a string");
        std::string repo{lua.get_string()};
        if (!lua.is_integer()) return push_error(lua, "assetId must be an integer");
        const int64_t id = lua.get_integer();
        if (!lua.is_string()) return push_error(lua, "fileName must be a string");
        std::string file{lua.get_string()};
        int64_t size = 0;
        if (lua.is_integer()) size = lua.get_integer();
        if (!ok_name(repo, "Its3rr0rsWRLD/DLT-", "")) return push_error(lua, "not a DLT mod repository");
        if (!ok_name(file, "DLT-", ".dltmod")) return push_error(lua, "not a .dltmod file name");
        if (id <= 0) return push_error(lua, "bad asset id");
        const std::string path = "/repos/" + repo + "/releases/assets/" + std::to_string(id);
        int slot;
        {
            std::lock_guard lk(g_dl_mx);
            if (g_dls.size() >= 8) return push_error(lua, "too many downloads");
            slot = g_dl_next++;
            g_dls[slot] = Download{};
        }
        std::thread(do_download, slot, widen(path), widen(file), size).detach();
        lua.set_integer(slot);
        return 1;
    }

    int lua_download_result(const LuaMadeSimple::Lua& lua)
    {
        if (!lua.is_integer()) { lua.set_nil(); return 1; }
        const int slot = static_cast<int>(lua.get_integer());
        std::lock_guard lk(g_dl_mx);
        auto it = g_dls.find(slot);
        if (it == g_dls.end()) { lua.set_bool(false); lua.set_string("unknown download"); return 2; }
        if (it->second.state != 2) { lua.set_nil(); return 1; }
        lua.set_bool(it->second.ok);
        lua.set_string(it->second.msg);
        g_dls.erase(it);
        return 2;
    }

    int lua_restart(const LuaMadeSimple::Lua& lua)
    {
        wchar_t exe[MAX_PATH * 2]{};
        GetModuleFileNameW(nullptr, exe, MAX_PATH * 2);
        std::wstring cmd = GetCommandLineW();
        // the new process's loader waits for this one to be gone (its files are still in use until then)
        SetEnvironmentVariableW(L"DLT_WAIT_PID", std::to_wstring(GetCurrentProcessId()).c_str());
        STARTUPINFOW si{};
        si.cb = sizeof(si);
        PROCESS_INFORMATION pi{};
        std::wstring dir = exe;
        dir.resize(dir.find_last_of(L"\\/"));
        const BOOL ok = CreateProcessW(exe, cmd.data(), nullptr, nullptr, FALSE, 0, nullptr, dir.c_str(), &si, &pi);
        SetEnvironmentVariableW(L"DLT_WAIT_PID", nullptr);
        if (!ok) return push_error(lua, ("could not start the game again (" + std::to_string(GetLastError()) + ")").c_str());
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        lua.set_bool(true);
        return 1;
    }

    void register_into(LuaMadeSimple::Lua* lua)
    {
        if (!lua) return;
        lua->register_function("DLTH_Download", lua_download);
        lua->register_function("DLTH_DownloadResult", lua_download_result);
        lua->register_function("DLTH_Restart", lua_restart);
        lua->register_function("DLTH_SteamJoin", lua_steam_join);
        lua->register_function("DLTH_Fetch", lua_fetch);
        lua->register_function("DLTH_FetchResult", lua_fetch_result);
        lua->register_function("DLTH_Report", lua_report);
        lua->register_function("DLTH_ReportStatus", lua_report_status);
        lua->register_function("DLTH_Version", lua_version);
        lua->register_function("DLTH_Now", lua_now);
        lua->register_function("DLTH_P2PRead", lua_p2p_read);
        lua->register_function("DLTH_P2PSend", lua_p2p_send);
        lua->register_function("DLTH_Snapshot", lua_snapshot);
        lua->register_function("DLTH_ImportMany", lua_import_many);
        lua->register_function("DLTH_Block", lua_block);
        lua->register_function("DLTH_UnblockAll", lua_unblock_all);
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
