// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 OrcaPad contributors
//
// OrcaPad adapter: the configuration header expat's own build system would
// generate (expat is fetched as sources and compiled directly, see
// Bridge/engine-sources.sh). Same feature set as expat's CMake defaults.
#pragma once

#define XML_NS 1
#define XML_DTD 1
#define XML_GE 1
#define XML_CONTEXT_BYTES 1024
#define HAVE_MEMMOVE 1
#define HAVE_STDINT_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_UNISTD_H 1
#define HAVE_FCNTL_H 1

// Little-endian on every target built here (arm64 iOS, x86-64/arm64 hosts).
#define BYTEORDER 1234

// Entropy for the hash salt.
#if defined(__APPLE__)
#  define HAVE_ARC4RANDOM_BUF 1
#else
#  define HAVE_GETRANDOM 1
#  define XML_DEV_URANDOM 1
#endif
