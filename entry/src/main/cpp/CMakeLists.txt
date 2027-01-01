cmake_minimum_required(VERSION 3.16)
project(skydive_ohos_native C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)

set(HDC_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/hdc)
set(SECUREC_DIR ${CMAKE_CURRENT_SOURCE_DIR}/third_party/securec)
set(APP_DIR ${CMAKE_CURRENT_SOURCE_DIR}/app)

# ---------------------------------------------------------------------------
# bounds_checking_function (securec, Apache-2.0) - strcpy_s/memcpy_s/...
# ---------------------------------------------------------------------------
file(GLOB SECUREC_SRC ${SECUREC_DIR}/src/*.c)
add_library(securec STATIC ${SECUREC_SRC})
target_include_directories(securec PUBLIC ${SECUREC_DIR}/include)
target_compile_options(securec PRIVATE -O2 -Wno-everything)

# ---------------------------------------------------------------------------
# Embedded OpenHarmony HDC host (official developtools_hdc, Apache-2.0)
# ---------------------------------------------------------------------------
file(GLOB HDC_COMMON_SRC ${HDC_DIR}/src/common/*.cpp)
file(GLOB HDC_HOST_SRC ${HDC_DIR}/src/host/*.cpp)

# Not linked in the embedded build:
#   auth.cpp             - OpenSSL based; replaced by app/ohos_auth.cpp (OHOS crypto)
#   hdc_ssl.cpp          - TLS-PSK transport for HDC_SUPPORT_ENCRYPT_TCP (disabled)
#   password.cpp         - only for HDC_SUPPORT_ENCRYPT_PRIVATE_KEY (disabled)
#   hdc_huks.cpp         - daemon-only HUKS key storage
#   credential_message.cpp - daemon-only credential helper
#   host/main.cpp        - CLI entry; replaced by app/hdc_embed.cpp
list(REMOVE_ITEM HDC_COMMON_SRC
    ${HDC_DIR}/src/common/auth.cpp
    ${HDC_DIR}/src/common/hdc_ssl.cpp
    ${HDC_DIR}/src/common/password.cpp
    ${HDC_DIR}/src/common/hdc_huks.cpp
    ${HDC_DIR}/src/common/credential_message.cpp
)
list(REMOVE_ITEM HDC_HOST_SRC ${HDC_DIR}/src/host/main.cpp)

add_library(skydive_hdc SHARED
    ${HDC_COMMON_SRC}
    ${HDC_HOST_SRC}
    ${APP_DIR}/ohos_auth.cpp
    ${APP_DIR}/hdc_embed.cpp
    ${APP_DIR}/napi_init.cpp
)

target_compile_definitions(skydive_hdc PRIVATE
    HDC_OHOS_EMBED
    HDC_HOST
    HARMONY_PROJECT
    HOST_OHOS
    USE_CONFIG_UV_THREADS
    SIZE_THREAD_POOL=8
    TEST_HASH
    HDC_MSG_HASH="TEST"
    OPENSSL_SUPPRESS_DEPRECATED
)

target_compile_options(skydive_hdc PRIVATE
    -O2
    -fexceptions
    -frtti
    -Wno-everything
)

target_include_directories(skydive_hdc PRIVATE
    ${HDC_DIR}/src/common
    ${HDC_DIR}/src/host
    ${SECUREC_DIR}/include
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/libusb_stub/include
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/libusb_stub/include/libusb
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/lz4_stub/include
)

target_link_libraries(skydive_hdc PRIVATE
    securec
    ace_napi.z
    uv
    hilog_ndk.z
    ohcrypto
    dl
)

# Native H.264 screen capture stream (OpenAI Skydive-style video source).
# Uses OH_AVScreenCapture in OH_ENCODED_STREAM mode; no HDC/JPEG/canvas path.
add_library(skydive_capture SHARED capture/skydive_capture.cpp)
target_compile_features(skydive_capture PRIVATE cxx_std_17)
target_compile_options(skydive_capture PRIVATE -O2 -fexceptions -frtti)
target_link_libraries(skydive_capture PRIVATE
    ace_napi.z
    hilog_ndk.z
    native_avscreen_capture.so
    dl
)
set_target_properties(skydive_capture PROPERTIES SKIP_BUILD_RPATH ON)
