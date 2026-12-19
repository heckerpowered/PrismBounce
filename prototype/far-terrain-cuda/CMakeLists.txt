cmake_minimum_required(VERSION 3.24)
project(prism_far_terrain LANGUAGES CXX CUDA)

set(MCCUDA_SOURCE "" CACHE PATH "Path to the minecraft-terrain-cuda checkout")
set(MCCUDA_WORLDGEN "" CACHE PATH "Directory produced by export-ir")
if(NOT EXISTS "${MCCUDA_SOURCE}/cuda/codegen/gen_router.py")
    message(FATAL_ERROR "Set MCCUDA_SOURCE to the checkout listed in README.md")
endif()
if(NOT MCCUDA_WORLDGEN)
    set(MCCUDA_WORLDGEN "${MCCUDA_SOURCE}/data/gamedata/26.3")
endif()
set(ir "${MCCUDA_WORLDGEN}/overworld_ir.json")
set(materials "${MCCUDA_WORLDGEN}/overworld_terrain.json")
if(NOT EXISTS "${ir}" OR NOT EXISTS "${materials}")
    message(FATAL_ERROR "Run the upstream export-ir task or set MCCUDA_WORLDGEN to its output directory")
endif()

find_package(Python3 REQUIRED COMPONENTS Interpreter)
set(codegen "${MCCUDA_SOURCE}/cuda/codegen")
set(router "${CMAKE_CURRENT_BINARY_DIR}/mccuda_router.cuh")
set(bounds "${CMAKE_CURRENT_BINARY_DIR}/density_bounds.cuh")
add_custom_command(OUTPUT "${router}" "${bounds}"
    COMMAND Python3::Interpreter "${CMAKE_CURRENT_SOURCE_DIR}/generate.py"
            "${codegen}" "${ir}" "${materials}" "${router}" "${bounds}"
    DEPENDS generate.py "${ir}" "${materials}" "${codegen}/gen_router.py" "${codegen}/ir.py"
    VERBATIM)
add_executable(prism_proxy proxy.cu "${router}" "${bounds}"
    "${MCCUDA_SOURCE}/cpu/src/ir.cpp" "${MCCUDA_SOURCE}/cpu/src/rng.cpp" "${MCCUDA_SOURCE}/cpu/src/seed_tables.cpp")
target_compile_features(prism_proxy PRIVATE cxx_std_20 cuda_std_20)
target_include_directories(prism_proxy PRIVATE "${CMAKE_CURRENT_BINARY_DIR}"
    "${MCCUDA_SOURCE}/cpu/include" "${MCCUDA_SOURCE}/cuda/include" "${MCCUDA_SOURCE}/third_party")
target_compile_definitions(prism_proxy PRIVATE PRISM_DENSITY_IR="${ir}" NOMINMAX)
target_compile_options(prism_proxy PRIVATE
    "$<$<COMPILE_LANGUAGE:CUDA>:--fmad=false;--ftz=false;--prec-div=true;--prec-sqrt=true;--expt-relaxed-constexpr>")
if(MSVC)
    target_compile_options(prism_proxy PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:/fp:precise;/utf-8>"
        "$<$<COMPILE_LANGUAGE:CUDA>:-Xcompiler=/fp:precise,/utf-8,/Zc:preprocessor>")
else()
    target_compile_options(prism_proxy PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-ffp-contract=off>"
        "$<$<COMPILE_LANGUAGE:CUDA>:-Xcompiler=-ffp-contract=off>")
endif()
