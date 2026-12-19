set(TARGET DLTHelper)
project(${TARGET})

add_library(${TARGET} SHARED "${CMAKE_CURRENT_SOURCE_DIR}/src/dllmain.cpp")
target_link_libraries(${TARGET} PUBLIC UE4SS winhttp)
