// Minimal stand-in for the depends-generated librustzcash.h.
//
// The standalone KAT gate compiles verus_clhash_portable.cpp, which
// includes pbaas/reserves.h; reserves.h includes "librustzcash.h" but
// uses no librustzcash symbols itself. In a full build the real header
// comes from depends and this directory is NOT on the include path.
// Keep this file empty of declarations: it only satisfies the include so
// the consensus KAT gates stay buildable without a depends tree.
#ifndef LIBRUSTZCASH_INCLUDE_H_
#define LIBRUSTZCASH_INCLUDE_H_

#endif
