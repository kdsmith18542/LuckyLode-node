// Copyright (c) 2026 Lucky Lode developers
// Distributed under the MIT software license, see the accompanying
// file COPYING or http://www.opensource.org/licenses/mit-license.php
//
// Prize Fund + Luckynode Draw money rules (doc 06 §6.7, rev 1.3) —
// exact executable mirror of the Rust reference `lm-rewards::prize`.
// The prize fund is the third consensus fund: the jackpot-levy slice
// that overflows the reserve cap is credited to it every block (it was
// unspendable bookkeeping before rev 1.3), and only Luckynode Draw
// claims spend it. All amounts are base units (uint64); all division
// floors; intermediates saturate, never wrap. Pure header-only math:
// no chain state, no consensus deps, so the KAT runner
// (`lucky_prize_kat.cpp`) compiles standalone.
#ifndef LUCKYLODE_LUCKY_PRIZE_H
#define LUCKYLODE_LUCKY_PRIZE_H

#include <stdint.h>
#include <string>
#include <vector>
#include <utility>
#include <string.h>

namespace lucky_prize
{

// Genesis seed: 1,000 LKYL (doc 06 §6.7.1 — same consensus-locked
// pattern as the jackpot/pot seeds; mainnet value finalized at the
// ceremony).
static const uint64_t PRIZE_SEED = 100000000000ULL;

// Draw budget: slice of the trailing epoch's prize inflow, per-myriad
// (1000 = 10%, frozen — the pool-era v1 default).
static const uint64_t PRIZE_SLICE_BPS = 1000;
static const uint64_t PRIZE_SLICE_DENOM = 10000;

// Balance-aware budget (rev 1.4, 2026-11-28): the accumulated fund
// pays out a fixed slice of its own balance each epoch, so the fund
// stabilizes at ~45 epochs of inflow instead of growing without bound
// (the trailing-inflow slice alone retained 90% forever). 200 = 2% per
// epoch; the equilibrium buffer is (100% - 10%) / 2% = 45 epochs.
static const uint64_t PRIZE_BALANCE_BPS = 200;
static const uint64_t PRIZE_BALANCE_DENOM = 10000;

// Seed release: the genesis seed pays out as a fixed per-epoch release
// (seed / 1000 = 1 LKYL per epoch at the 1,000 LKYL seed — the fund's
// front-load, draining over ~1,000 epochs). Without it a pure
// inflow-slice budget would recycle organic inflow forever while the
// seed sat dead (doc 06 §6.7.3).
static const uint64_t PRIZE_SEED_RELEASE_DIVISOR = 1000;

// Minimum staked value for Draw weight: 1 LKYL (sats). An identity with
// no coinstake to its primary address in the window has no weight — the
// Draw is the stakers' layer (doc 06 §6.7.2).
static const uint64_t PRIZE_MIN_STAKE_SATS = 100000000ULL;

/// Stake-weighted draw weight: staked sats × tenure tier / 1000
/// (tiers 1000/1500/2000), saturating. Splitting coins across
/// identities is weight-neutral: the same coins produce the same
/// coinstakes, and only one address is paid per stake.
inline uint64_t StakeWeight(uint64_t stakeSats, uint64_t tierBps)
{
    __uint128_t w = (__uint128_t)stakeSats * (__uint128_t)tierBps / 1000;
    return w > ~uint64_t(0) ? ~uint64_t(0) : (uint64_t)w;
}

/// Credit one block's overflow into the fund (saturating).
inline uint64_t Credit(uint64_t balance, uint64_t overflow)
{
    uint64_t s = balance + overflow;
    return s < balance ? ~uint64_t(0) : s;
}

/// Prize inflow over a trailing window: the fund moved from
/// `balance_then` to `balance_now` while `claims` left it, so the
/// inflow is the rise plus what was drained (saturating: a window that
/// starts after a drain under-counts only when claims exceed credit,
/// which the caller caps by construction).
inline uint64_t TrailingInflow(uint64_t balance_now, uint64_t balance_then, uint64_t claims)
{
    // credits = (balance_now - balance_then) + claims, signed, floored
    // at zero: a window that starts after a large drain can under-count,
    // which only makes the budget smaller — fail-safe.
    __int128_t delta = (__int128_t)balance_now - (__int128_t)balance_then + (__int128_t)claims;
    return delta > 0 ? (uint64_t)delta : 0;
}

/// Seed release for one epoch: seed / 1000 (0 when seed is 0).
inline uint64_t SeedRelease(uint64_t seed)
{
    return seed / PRIZE_SEED_RELEASE_DIVISOR;
}

/// Draw budget: the slice of the trailing inflow plus the fixed seed
/// release, capped at the fund balance (a draw may only spend what the
/// fund holds). Zero inflow still pays the seed release — the fund's
/// front-load — while organic inflow scales the budget with hashrate.
/// Legacy (pre-activation) formula; kept for old blocks/replays.
inline uint64_t Budget(uint64_t inflow, uint64_t balance, uint64_t slice_bps, uint64_t seed)
{
    __uint128_t slice = (__uint128_t)inflow * (__uint128_t)slice_bps / (__uint128_t)PRIZE_SLICE_DENOM;
    uint64_t budget = (uint64_t)slice + SeedRelease(seed);
    return budget > balance ? balance : budget;
}

/// Balance-aware draw budget (rev 1.4): the trailing-inflow slice, the
/// seed release, plus a slice of the accumulated balance, capped at the
/// balance. The balance term pays out the retained inflow and stabilizes
/// the fund at approximately (1 - slice_bps/10000) / (balance_bps/10000)
/// epochs of inflow (2% balance => 45 epochs at the 10% inflow slice).
inline uint64_t BudgetWithBalance(uint64_t inflow, uint64_t balance, uint64_t slice_bps,
                                  uint64_t seed, uint64_t balance_bps)
{
    __uint128_t slice = (__uint128_t)inflow * (__uint128_t)slice_bps / (__uint128_t)PRIZE_SLICE_DENOM;
    __uint128_t balanceSlice = (__uint128_t)balance * (__uint128_t)balance_bps / (__uint128_t)PRIZE_BALANCE_DENOM;
    __uint128_t budget = slice + balanceSlice + SeedRelease(seed);
    return budget > (__uint128_t)balance ? balance : (uint64_t)budget;
}

/// Deterministic tenure-weighted winner over the entrant set:
/// `r = u64(seed[..8] LE) % total-weight`, walked id-ascending — the
// byte-for-byte mirror of the pool-era v1 `draw_winner` (lm-luckynode),
/// kept identical so the promotion changes no selection math. Returns
/// the winning id; empty entrants or zero total return "".
inline std::string Winner(const std::vector<std::pair<std::string, uint64_t>> &entrants, const uint8_t seed[32])
{
    if (entrants.empty())
        return "";
    unsigned __int128 total = 0;
    for (size_t i = 0; i < entrants.size(); i++)
    {
        total += (unsigned __int128)entrants[i].second;
    }
    if (total == 0)
        return "";
    uint64_t low;
    memcpy(&low, seed, 8); // seed[..8] little-endian, same as Rust
    unsigned __int128 r = (unsigned __int128)low % total;
    for (size_t i = 0; i < entrants.size(); i++)
    {
        unsigned __int128 w = (unsigned __int128)entrants[i].second;
        if (r < w)
            return entrants[i].first;
        r -= w;
    }
    return entrants.back().first;
}

} // namespace lucky_prize

#endif // LUCKYLODE_LUCKY_PRIZE_H
