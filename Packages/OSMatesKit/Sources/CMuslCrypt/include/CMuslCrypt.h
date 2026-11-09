#ifndef CMUSLCRYPT_H
#define CMUSLCRYPT_H

// From musl 1.2.5's src/crypt/crypt_sha512.c, carried unchanged. `output` holds at least 128 bytes; "*" is the answer to
// a key or setting it refuses, or to a failed self-test.
char *__crypt_sha512(const char *key, const char *setting, char *output);

#endif
