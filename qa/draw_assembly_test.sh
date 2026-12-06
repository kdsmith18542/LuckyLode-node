#!/bin/sh
# Luckynode Draw assembly test (doc 06 §6.7) — the consensus path the
# header KATs structurally cannot reach: entrant enumeration from the
# address index, liveness/tenure/revocation filtering, winner selection
# over live state, directed-claim validation, credit-once, the
# winner-script collision rule, and fund conservation across a reorg.
#
# Runs a disposable regtest node (no P2P, CPU `generate` only) through:
#   1. fund -> registernamecommitment -> registeridentity (ln-drawtest)
#   2. epoch-boundary claim lands paying the winner; node-side
#      prizeclaimepoch/claimamount agree exactly
#   3. credit-once: second block in the same epoch carries no claim
#   4. liveness expiry: a full epoch whose window excludes the last
#      update carries no claim (intermediate epochs WILL claim — the
#      registration heartbeat keeps them live; the test computes the
#      dry epoch from the actual registration height, not a guess)
#   5. renewal: updateidentity heartbeat -> claim lands again
#   6. reorg (runs here: the renewal claim is still the tip):
#      invalidateblock -> reserve reverts EXACTLY to the pre-claim
#      parent value; a replacement block re-claims the same amount
#   7. revocation: revokeidentity -> next full epoch carries no claim
#   8. collision: identity whose primary IS the miner payout -> node
#      restarted with -mineraddress; blocks accepted, claim skipped
#      (builder rule §6.7.3)
#
# All chain-state reads are tip-relative (`getjackpotinfo` with no height:
# this CLI forwards args as strings and the RPC wants an integer, so
# positional heights are avoided entirely). After every `generate` the
# tip IS the block just mined.
#
# Usage: qa/draw_assembly_test.sh [LUCKYD_BIN [LUCKYCLI_BIN]]
# Env: DRAW_EPOCH (default 6), DRAW_SCALE (era scale, default 10000),
#      DRAW_KEEPDIR=1 to keep the datadir on success (else only on failure).
# Exit 0 on PASS, 1 on FAIL. Weekly CI runs this after the full build;
# per-push KATs stay fast. The suite starts the node with a regtest-only
# POW-limit override (-lucky-pow-limit) so its ~50 blocks take seconds
# instead of the frozen 1/65536 target's minutes each. The override is
# hard-gated to -regtest in init.cpp; production chains and the KATs keep
# the frozen constant. Two RPC timeouts still matter: the CLI's default
# 900 s (a multi-block call can exceed it) and the node's server-side
# -rpcservertimeout (default 30 s); start_node raises both.
set -u

LUCKYD_BIN="${1:-./src/luckyd}"
LUCKY_BIN="${2:-./src/lucky}"
DRAW_EPOCH="${DRAW_EPOCH:-6}"
DRAW_SCALE="${DRAW_SCALE:-10000}"
RPCPORT=12101
PPORT=12100
D="$(mktemp -d "${TMPDIR:-/tmp}/draw-asm.XXXXXX")"
PASS=1
# A controlled conf: the node writes its own LUCKYLODE.conf on first start
# with the default rpcport, which then BEATS the CLI -rpcport on restart.
# Passing -conf keeps every start on our ports/credentials.
CONF="$D/lucky.conf"
cat > "$CONF" <<EOF
rpcuser=u
rpcpassword=p
rpcport=$RPCPORT
port=$PPORT
server=1
EOF

log() { echo "[draw-asm] $*"; }
die() { echo "[draw-asm] FAIL: $*" >&2; PASS=0; }

cli() { "$LUCKY_BIN" -regtest -datadir="$D" -conf="$CONF" -rpcuser=u -rpcpassword=p -rpcport=$RPCPORT -rpcclienttimeout=3600 "$@"; }
py() { python3 -c "import sys,json; d=json.load(sys.stdin); print($1)"; }
height() { cli getblockcount; }
# Tip-relative chain reads (tip == last mined block at every call site).
tip_prize() { cli getjackpotinfo | py "d['prize']"; }
tip_claim_epoch() { cli getjackpotinfo | py "d.get('prizeclaimepoch', 0)"; }
tip_claim_amount() { cli getjackpotinfo | py "d.get('prizeclaimamount', 0)"; }
# coinbase outputs (past the normal first) paying ADDR with value>0, in sats
coinbase_pays() { # coinbase_pays <blockhash> <addr> -> sats or empty
    cli getblock "$1" 2 | python3 -c "
import sys,json
b = json.load(sys.stdin)
found = ''
for v in b['tx'][0]['vout'][1:]:
    if '$2' in v.get('scriptPubKey', {}).get('addresses', []) and v['value'] > 0:
        found = str(int(round(v['value'] * 100000000)))
        break
print(found)"
}

cleanup() {
    timeout 15 "$LUCKY_BIN" -regtest -datadir="$D" -conf="$CONF" -rpcuser=u -rpcpassword=p \
        -rpcport=$RPCPORT -rpcclienttimeout=10 stop >/dev/null 2>&1 || true
    sleep 2
    if [ "$PASS" = "1" ] && [ "${DRAW_KEEPDIR:-0}" != "1" ]; then
        rm -rf "$D"
        log "datadir removed (pass)"
    else
        log "datadir kept at $D"
    fi
}
trap cleanup EXIT INT TERM

[ -x "$LUCKYD_BIN" ] || { die "luckyd not executable: $LUCKYD_BIN"; exit 1; }

start_node() { # start_node [extra flags...]
    "$LUCKYD_BIN" -regtest -ac_algo=luckyhash -datadir="$D" -conf="$CONF" \
        -rpcuser=u -rpcpassword=p -rpcport=$RPCPORT -port=$PPORT \
        -listen=0 -dnsseed=0 -maxconnections=0 -daemon -rpcservertimeout=3600 \
        -lucky-prize-epoch="$DRAW_EPOCH" -lucky-era-scale="$DRAW_SCALE" \
        -lucky-prize-stake-weight=0 \
        -lucky-coinbase-maturity=2 \
        -lucky-pow-limit=7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff \
        "$@" >/dev/null 2>&1 || die "node failed to start"
    for i in $(seq 1 90); do
        height >/dev/null 2>&1 && break
        sleep 2
    done
    height >/dev/null 2>&1 || { die "RPC never came up"; exit 1; }
}

log "starting regtest node (epoch=$DRAW_EPOCH scale=$DRAW_SCALE) in $D"
start_node

# --- 1. fund -------------------------------------------------------------
log "funding via generate"
# Fund in single-block calls: with the regtest target override these are
# quick; two identity registrations (draw identity + recovery identity)
# need ~205 LKYL at the frozen 100 LKYL registration cost.
for i in $(seq 1 20); do
    cli generate 1 >/dev/null || die "generate failed"
done
BAL="$(cli getbalance)"
log "balance: $BAL (height $(height))"
python3 -c "import sys; sys.exit(0 if float('$BAL') >= 205 else 1)" || die "balance $BAL < 205, registrations unaffordable"

CONTROL="$(cli getnewaddress)"
WINNER="$(cli getnewaddress)"
log "control=$CONTROL winner=$WINNER"

# A recovery identity (not in the ln- namespace, so not a draw entrant)
# is required: an identity cannot be revoked while it is its own recovery
# authority, and the draw's revoked filter needs a revocable identity.
log "recovery identity"
REC_COMMIT="$(cli registernamecommitment recovery-test "$CONTROL")" || die "recovery commit failed"
echo "$REC_COMMIT" | python3 -c "
import sys,json
c = json.load(sys.stdin)
reg = {'txid': c['txid'], 'namereservation': c['namereservation'],
       'identity': {'name': 'recovery-test', 'primaryaddresses': ['$CONTROL']}}
print(json.dumps(reg))" > "$D/recovery.json"
cli generate 1 >/dev/null || die "recovery commit-confirm failed"
cli registeridentity "$(cat "$D/recovery.json")" >/dev/null || die "recovery register failed"
cli generate 1 >/dev/null || die "recovery register-confirm failed"
REC_ID="$(cli getidentity 'recovery-test.LUCKYLODE@' | py "d['identity']['identityaddress']")" || die "recovery getidentity failed"
log "recovery-test = $REC_ID"

# --- 2. commit -> register -----------------------------------------------
log "name commitment"
COMMIT_JSON="$(cli registernamecommitment ln-drawtest "$CONTROL")" || die "commit failed"
echo "$COMMIT_JSON" | python3 -c "
import sys,json
c = json.load(sys.stdin)
reg = {'txid': c['txid'], 'namereservation': c['namereservation'],
       'identity': {'name': 'ln-drawtest', 'primaryaddresses': ['$WINNER'],
                    'recoveryauthority': '$REC_ID'}}
print(json.dumps(reg))" > "$D/register.json"
cli generate 1 >/dev/null || die "commit-confirm generate failed"
log "identity registration"
REG_TX="$(cli registeridentity "$(cat "$D/register.json")")" || die "registeridentity failed"
log "registration tx: $REG_TX"
cli generate 1 >/dev/null || die "register-confirm generate failed"
R="$(height)"
cli getidentity 'ln-drawtest.LUCKYLODE@' >/dev/null || die "getidentity failed"
log "ln-drawtest confirmed at h$R"

# --- 3. first draw claim ---------------------------------------------------
log "mining for the first draw claim (registration h$R)"
EPOCH_CLAIM_H=0; EPOCH_CLAIM_V=0
for i in $(seq 1 16); do
    H="$(cli generate 1 | py "d[0]")" || die "generate failed"
    HH="$(cli getblock "$H" 1 | py "d['height']")"
    HIT="$(coinbase_pays "$H" "$WINNER")"
    if [ -n "$HIT" ]; then
        EPOCH_CLAIM_H="$HH"; EPOCH_CLAIM_V="$HIT"; break
    fi
done
[ "$EPOCH_CLAIM_H" != "0" ] || die "no draw claim landed within 16 blocks"
EPOCH_NUM=$(( EPOCH_CLAIM_H / DRAW_EPOCH ))
log "claim at h$EPOCH_CLAIM_H (epoch $EPOCH_NUM): $EPOCH_CLAIM_V sats to $WINNER"
# Node-side markers must agree exactly (tip == the claim block).
[ "$(tip_claim_epoch)" = "$EPOCH_NUM" ] || die "prizeclaimepoch $(tip_claim_epoch) != $EPOCH_NUM"
[ "$(tip_claim_amount)" = "$EPOCH_CLAIM_V" ] || die "prizeclaimamount $(tip_claim_amount) != coinbase $EPOCH_CLAIM_V"

# --- 4. credit-once -------------------------------------------------------
log "credit-once: mining the next block in epoch $EPOCH_NUM"
H2HASH="$(cli generate 1 | py "d[0]")"
H2="$(cli getblock "$H2HASH" 1 | py "d['height']")"
if [ "$(( H2 / DRAW_EPOCH ))" = "$EPOCH_NUM" ]; then
    [ -z "$(coinbase_pays "$H2HASH" "$WINNER")" ] || die "second claim in epoch $EPOCH_NUM (credit-once broken)"
    log "no second claim at h$H2 (credit-once holds)"
else
    log "note: h$H2 crossed into epoch $(( H2 / DRAW_EPOCH )), credit-once check skipped"
fi

# --- 5. liveness expiry -----------------------------------------------------
# The registration heartbeat at h$R keeps every epoch with
# boundary-epochLen <= R live. The first DRY epoch starts at the first
# boundary B with B-$DRAW_EPOCH > $R. Intermediate epochs WILL claim
# (correctly) — the test only asserts dryness where dryness is due.
DRY_FROM=$(( (R / DRAW_EPOCH + 2) * DRAW_EPOCH ))
log "liveness: registration h$R, dry from boundary h$DRY_FROM; mining through"
DRY_OK=1; SAW_DRY_EPOCH=0
for i in $(seq 1 $(( DRAW_EPOCH * 3 + 6 ))); do
    HX="$(cli generate 1 | py "d[0]")" || die "generate failed"
    HXHT="$(cli getblock "$HX" 1 | py "d['height']")"
    HXEPOCH=$(( HXHT / DRAW_EPOCH ))
    HITX="$(coinbase_pays "$HX" "$WINNER")"
    if [ "$HXHT" -ge "$DRY_FROM" ]; then
        SAW_DRY_EPOCH=1
        if [ -n "$HITX" ]; then
            DRY_OK=0; die "claim at h$HXHT (epoch $HXEPOCH) with no live entrant"
        fi
        if [ "$HXHT" -ge $(( DRY_FROM + DRAW_EPOCH )) ]; then
            break # a full dry epoch observed
        fi
    fi
done
[ "$SAW_DRY_EPOCH" = "1" ] || die "never reached the dry epoch"
[ "$DRY_OK" = "1" ] && log "expiry holds (full dry epoch, no out-of-window claim)"

# --- 6. renewal -------------------------------------------------------------
log "renewal heartbeat"
# Land the heartbeat IN an epoch-boundary block (testnet h120/h121 shape):
# liveness resolves identities as of the boundary, so this update makes the
# identity live for that epoch, and the claim must land in the very next
# block. a89a397a's entrant scan stopped at the boundary parent, missed the
# update and rejected that claim — fresh nodes stalled at testnet h121.
while :; do
    PRE_H="$(height)" || { die "RPC lost before the boundary heartbeat"; exit 1; }
    [ $(( (PRE_H + 1) % DRAW_EPOCH )) -eq 0 ] && break
    cli generate 1 >/dev/null || { die "pre-boundary generate failed"; exit 1; }
done
IDENT_JSON="$(cli getidentity 'ln-drawtest.LUCKYLODE@' | python3 -c "import sys,json; print(json.dumps(json.load(sys.stdin)['identity']))")"
cli updateidentity "$IDENT_JSON" >/dev/null || die "updateidentity failed"
cli generate 1 >/dev/null || die "heartbeat-confirm generate failed"
U="$(height)"
[ $(( U % DRAW_EPOCH )) -eq 0 ] || { die "heartbeat confirmed at h$U, not on a boundary"; exit 1; }
log "heartbeat confirmed in boundary block h$U; mining for the renewal claim"
RENEW_H=0; RENEW_V=0; RENEW_PARENT=0
for i in $(seq 1 $(( DRAW_EPOCH * 2 + 4 ))); do
    RENEW_PARENT="$(tip_prize)"
    RH="$(cli generate 1 | py "d[0]")" || die "generate failed"
    RHH="$(cli getblock "$RH" 1 | py "d['height']")"
    RHIT="$(coinbase_pays "$RH" "$WINNER")"
    if [ -n "$RHIT" ]; then RENEW_H="$RHH"; RENEW_V="$RHIT"; break; fi
done
[ "$RENEW_H" != "0" ] || die "no renewal claim after heartbeat"
[ "$RENEW_H" = "$(( U + 1 ))" ] || { die "renewal claim at h$RENEW_H, expected h$(( U + 1 )) (first block after the boundary)"; exit 1; }
log "renewal claim at h$RENEW_H: $RENEW_V sats (parent prize $RENEW_PARENT)"

# --- 7. reorg conservation (the claim is still the tip) ----------------------
RENEW_HASH="$(cli getblockhash "$RENEW_H")"
log "invalidating claim block h$RENEW_H"
cli invalidateblock "$RENEW_HASH" >/dev/null || die "invalidateblock failed"
AFTER_PRIZE="$(tip_prize)"
[ "$AFTER_PRIZE" = "$RENEW_PARENT" ] || die "reserve after invalidate $AFTER_PRIZE != parent $RENEW_PARENT"
log "reserve reverted exactly to parent value"
NEW_HASH="$(cli generate 1 | py "d[0]")" || die "replacement generate failed"
NEW_H="$(cli getblock "$NEW_HASH" 1 | py "d['height']")"
[ "$NEW_H" = "$RENEW_H" ] || die "replacement height $NEW_H != $RENEW_H"
NEW_V="$(coinbase_pays "$NEW_HASH" "$WINNER")"
[ -n "$NEW_V" ] || die "no re-claim on the replacement branch"
[ "$NEW_V" = "$RENEW_V" ] || die "re-claim $NEW_V != original $RENEW_V (same epoch/subsidy)"
log "re-claim identical ($NEW_V sats); conservation holds across the reorg"

# --- 8. revocation ------------------------------------------------------------
log "revoking ln-drawtest"
cli revokeidentity 'ln-drawtest.LUCKYLODE@' >/dev/null || die "revokeidentity failed"
cli generate 1 >/dev/null || die "revoke-confirm generate failed"
log "mining two full epochs post-revoke (must be dry)"
for i in $(seq 1 $(( DRAW_EPOCH * 2 ))); do
    VH="$(cli generate 1 | py "d[0]")" || die "generate failed"
    VHH="$(cli getblock "$VH" 1 | py "d['height']")"
    [ -z "$(coinbase_pays "$VH" "$WINNER")" ] || die "claim landed for a revoked identity at h$VHH"
done
log "revocation holds across two full epochs"

# --- 9. collision: winner script == miner payout ------------------------------
# Register an identity whose primary will be the internal miner's payout,
# then restart with -mineraddress pointing at it. `generate` pays a fresh
# wallet key per call and ignores -mineraddress, so this phase must use
# the -gen internal miner (the builder that has the collision rule).
# The builder must skip the claim and the block must still be accepted.
COLL_PRIM="$(cli getnewaddress)"
COLL_CTL="$(cli getnewaddress)"
log "collision primary: $COLL_PRIM"
COLL_COMMIT="$(cli registernamecommitment ln-collide "$COLL_CTL")" || die "collide commit failed"
echo "$COLL_COMMIT" | python3 -c "
import sys,json
c = json.load(sys.stdin)
reg = {'txid': c['txid'], 'namereservation': c['namereservation'],
       'identity': {'name': 'ln-collide', 'primaryaddresses': ['$COLL_PRIM']}}
print(json.dumps(reg))" > "$D/collide.json"
cli generate 1 >/dev/null || die "collide-commit confirm failed"
cli registeridentity "$(cat "$D/collide.json")" >/dev/null || die "collide register failed"
cli generate 1 >/dev/null || die "collide-register confirm failed"
COLL_CONF_H="$(height)"
log "ln-collide registered/confirmed at h$COLL_CONF_H; restarting the internal miner"
cli stop >/dev/null 2>&1 || die "stop for mineraddress restart failed"
# CLI stop returns before the daemon releases the datadir; a new start
# inside that window fails to lock and -daemon still reports success.
for i in $(seq 1 30); do
    height >/dev/null 2>&1 || break
    sleep 1
done
sleep 1
start_node -gen=1 -genproclimit=1 -mineraddress="$COLL_PRIM" -minetolocalwallet=0
COLL_EPOCH=$(( COLL_CONF_H / DRAW_EPOCH + 1 ))
COLL_BOUNDARY=$(( COLL_EPOCH * DRAW_EPOCH ))
log "mining with -mineraddress into collision epoch $COLL_EPOCH (boundary h$COLL_BOUNDARY)"
for i in $(seq 1 120); do
    [ "$(height)" -ge $(( COLL_BOUNDARY + 1 )) ] && break
    sleep 1
done
[ "$(height)" -ge $(( COLL_BOUNDARY + 1 )) ] || die "internal miner never reached the collision boundary"
BOUNDARY_HASH="$(cli getblockhash "$COLL_BOUNDARY")" || die "getblockhash failed"
[ -n "$(coinbase_pays "$BOUNDARY_HASH" "$COLL_PRIM")" ] && die "claim landed on the collision boundary (builder skipped nothing)"
[ "$(cli getjackpotinfo | py "d.get('prizeclaimepoch', 0)")" = "0" ] || die "collision boundary claimed (prize marker set)"
log "collision holds (block accepted, no claim)"

if [ "$PASS" = "1" ]; then log "ALL DRAW-ASSEMBLY CHECKS PASSED"; else log "FAILURES PRESENT"; fi
exit $(( 1 - PASS ))
