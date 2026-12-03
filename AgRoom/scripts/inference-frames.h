// Private stdin/stdout protocol between the signed app and its offline helpers.
#pragma once
#include <arpa/inet.h>
#include <cstdio>
#include <string>

static bool read_frame(std::string & text, size_t limit) {
    uint32_t length = 0;
    if (std::fread(&length, sizeof(length), 1, stdin) != 1) return false;
    size_t size = ntohl(length);
    if (size == 0 || size > limit) return false;
    text.resize(size);
    return std::fread(text.data(), 1, size, stdin) == size;
}

static bool write_frame(const void * bytes, uint32_t size) {
    const uint32_t length = htonl(size);
    return std::fwrite(&length, sizeof(length), 1, stdout) == 1 &&
           std::fwrite(bytes, 1, size, stdout) == size && std::fflush(stdout) == 0;
}
