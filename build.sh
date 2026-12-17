# Builds cutcheck with what the system has for that.
set -e
as -arch arm64 -o cutcheck.o cutcheck.s
ld -arch arm64 -platform_version macos 14.0 14.0 -syslibroot "$(xcrun --sdk macosx --show-sdk-path)" \
    -lSystem -e _main -o cutcheck cutcheck.o
shasum -a 256 cutcheck cutcheck.s
