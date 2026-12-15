cmake_minimum_required(VERSION 3.20)

if(NOT DEFINED PSXRECOMP_ROOT)
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/psxrecomp/runtime/runtime.cmake")
        set(PSXRECOMP_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/psxrecomp" CACHE PATH "Path to psxrecomp")
    else()
        set(PSXRECOMP_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../psxrecomp" CACHE PATH "Path to psxrecomp")
    endif()
endif()
if(NOT EXISTS "${PSXRECOMP_ROOT}/runtime/runtime.cmake")
    message(FATAL_ERROR
        "PSXRecomp runtime is missing: ${PSXRECOMP_ROOT}/runtime/runtime.cmake\n"
        "Set -DPSXRECOMP_ROOT=<path-to-psxrecomp>.")
endif()

project(TalesOfDestinyReborn LANGUAGES C CXX)

set(PSX_RECOMP_UI ON CACHE BOOL "Build the shared recomp-ui Dear ImGui launcher")
set(RECOMP_UI_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/recomp-ui" CACHE PATH "Path to recomp-ui")
set(PSX_NETPLAY OFF CACHE BOOL "Build with netplay support")
set(PSX_SETUP_WIZARD ON CACHE BOOL "Enable first-run disc picker wizard")

include("${PSXRECOMP_ROOT}/runtime/runtime.cmake")

set(PSX_PRELOADED_MODS "${CMAKE_CURRENT_SOURCE_DIR}/mods/preloaded")
if(NOT IS_DIRECTORY "${PSX_PRELOADED_MODS}")
    set(PSX_PRELOADED_MODS "NONE")
endif()

set(_TOD_BOXART_ARGS)
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/launcher_assets/img/boxart.tga")
    set(_TOD_BOXART_ARGS LAUNCHER_BOXART "${CMAKE_CURRENT_SOURCE_DIR}/launcher_assets/img/boxart.tga")
endif()

psxrecomp_add_game_runtime(psx-runtime
    PRELOADED_MODS_DIR "${PSX_PRELOADED_MODS}"
    ENABLE_SETUP_WIZARD
    WINDOW_TITLE "Tales of Destiny Reborn"
    DEFAULT_GAME_CONFIG_PATH "game.toml"
    MAX_PLAYERS 4
    ${_TOD_BOXART_ARGS}
    GEN_MARKER "generated/SLUS_006.26_dispatch.c"
    GEN_FULL_GLOB "generated/SLUS_006.26_full_*.c"
    CODEGEN_SETUP_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/src/codegen_setup.c"
    CODEGEN_SETUP_INCLUDE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/src"
    EXTRAS_SOURCES
        "${CMAKE_CURRENT_SOURCE_DIR}/src/tod_f1_settings.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/src/tod_voice_engine.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/src/tod_qol.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/src/tod_sweeper.cpp"
        "${CMAKE_CURRENT_SOURCE_DIR}/src/tod_ost_engine.cpp"
)

target_include_directories(psx-runtime PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${RECOMP_UI_ROOT}/src"
    "${RECOMP_UI_ROOT}/src/third_party/imgui"
    "${RECOMP_UI_ROOT}/src/third_party/imgui/backends"
)

foreach(_PSX_RUNTIME_CONFIG game.toml game_options.toml)
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${_PSX_RUNTIME_CONFIG}")
        add_custom_command(TARGET psx-runtime POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${CMAKE_CURRENT_SOURCE_DIR}/${_PSX_RUNTIME_CONFIG}"
                "$<TARGET_FILE_DIR:psx-runtime>/${_PSX_RUNTIME_CONFIG}"
            COMMENT "Staging ${_PSX_RUNTIME_CONFIG}"
            VERBATIM)
    endif()
endforeach()
