/* MetaWork ships little-endian Windows and macOS targets. Only namespace-aware
 * XML decoding is needed. General entities and parameter entities are disabled. */
#define BYTEORDER 1234
#define XML_NS 1
#define XML_GE 0
#define XML_CONTEXT_BYTES 0
#ifndef _WIN32
#define HAVE_ARC4RANDOM_BUF 1
#endif
