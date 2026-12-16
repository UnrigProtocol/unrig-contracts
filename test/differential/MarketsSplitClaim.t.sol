// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {SplitMirror} from "../base/SplitMirror.sol";
import {IMarkets} from "../../src/interfaces/IMarkets.sol";
import {ClaimInputs, InputKind, PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Executes `MarketsSplit.claimInputs` for real and diffs it against `Markets.claimInputs`.
///
/// `MarketsSplit` only compiles with via-IR (Stack too deep under legacy), while the test tree as a whole does not
/// compile with via-IR (`Fixture.deployFixture()` runs out of Yul stack). No single backend builds both.
///
/// Approach: the test unit is still compiled with legacy. The via-IR creation code of `MarketsSplit` is read with
/// `vm.getCode` and deployed with a real `create` (the constructor runs and writes the immutables, unlike `etch`ing
/// the deployedBytecode, which would leave all 14 immutables at 0), then driven through a cast to `IMarkets`
/// (`MarketsSplit` does not declare `is IMarkets`, but its ABI has `claimInputs` with the same selector, so the cast
/// works). The 9 missing members (`marketView` / `optionView` / `positionView` / `userMarketView` /
/// `weightView` / `bondHead` / `bondOption` / `promoterOption` / `quoteExit`) are never called: they always revert.
///
/// ===== How "the same storage state" is guaranteed (slots computed from the storage layout, seeded one by one) =====
///
/// (1) Both sides have exactly the same `storageLayout`; this is the precondition:
///     in `out/Markets.sol/Markets.json` and `out-ir-chk/MarketsSplit.sol/MarketsSplit.json`, the ten top-level
///     entries of `storageLayout.storage` (0 `marketCount` … 9 `userBondTotal`) match in slot, offset, label and
///     type; the members of the four structs `Mkt` (12 slots / 384 bytes), `Opt` (5/160), `Pos` (2/64) and
///     `Promo` (3/96) match in slot and in-slot offset as well (the only difference is the AST id in type names).
///
/// (2) Nested mappings: for `mapping(K => V)` at slot p, `m[k]` is at `keccak256(pad32(k) ‖ pad32(p))`; nested
///     levels chain (the slot computed for the outer level is the inner level's p). Value-type keys are always
///     left-padded to 32 bytes; `uint8 key` / `uint32 pid` are cast to `uint256` before `abi.encode`, so that
///     changing a key type to `bytesN` (right-padded) later cannot silently change the result.
///     `pos[mid][user][i][pid]` has four levels: `keccak(pid ‖ keccak(i ‖ keccak(user ‖ keccak(mid ‖ 4))))`.
///     Structs are not hashed again: `m[k]` gives the first slot, and members count on from there by the
///     storageLayout slot column.
///
/// (3) Struct packing: `vm.store` / `vm.load` work on whole 32-byte slots, while `Mkt` packs five fields
///     (`creator|assetIdx|n|startTime|endTime`) into slot M0 and six into M9. So whole slots are always copied,
///     never split into bits: since both sides pack at identical bit offsets (see (1)), every field lands in the
///     same place. Copying field by field would be the risky option (it means re-implementing masks and shifts).
///
/// (4) Which slots are seeded: not only the slots a given call reads, but the fixture's whole footprint:
///     slot 0 `marketCount`, all 12 slots of `mkt[mid]`, 5 slots each of `opt[mid][i]` for four option indexes, and
///     `promo`/`pos`/`um`/`bondShares`/`userBondShares`/`userBondTotal` copied key by key, whole slots, over the
///     full product {four users} × {four option indexes} × {four pids}: 300+ slots in one pass.
///     So whatever (user, key, pid) a test passes falls inside the seeded range, with no per-test adjustment.
///
/// (5) How to show the state really is the same (not "I believe I seeded everything"): with `record()` /
///     `accesses(address)`, every differential check records the slots both sides actually read, then (i) asserts
///     `vm.load(markets, s) == vm.load(split, s)` for each of them and (ii) asserts the two read-sets contain each
///     other. So "both sides read the same values" is measured, not inferred; a slot left out of the seeding that is
///     nonzero on the `Markets` side fails (i) immediately.
///     `test_non_degenerate_unseeded_split_differs` is the non-degeneracy control: an unseeded split returns all
///     zeros, clearly unequal to `Markets`, which shows the equalities that follow are not "0 == 0".
///
/// (6) Time: `claimInputs` computes T / G on the fly via `_tNow → _gNow → _clamp(block.timestamp)`. Both calls are
///     made in the same test transaction at the same block.timestamp, so the time input is identical by
///     construction; this is also why the two calls must never be separated by a `vm.warp`.
///
/// ===== Coverage =====
/// All five `kind`s: POSITION_WIN (no-promoter key / promoter key / another option / key out of range / ghost pid),
/// REFUND (two users + one who never bought), BOND (the option the creator bond is bound to / an option the user
/// bonded on / the Void share at `key == n` / out of range at `key > n`), CREATOR (before / after finalizing),
/// REFERRAL (before / after finalizing / another pid / ghost pid), plus two "reads 0, no revert" cases:
/// `kind ≥ 5` and a market that does not exist.
///
/// ===== Build prerequisite =====
/// Needs a fresh `out-ir-chk/MarketsSplit.sol/MarketsSplit.json`. `fs_permissions` in `foundry.toml` must also
/// allow reading `./out-ir-chk`.
contract MarketsSplitClaimTest is TestBase, Live, SplitMirror {
    address private constant CREATOR = address(0xC0);
    address private constant BOB = address(0xB0B);
    address private constant CAROL = address(0xCA401);
    address private constant STRANGER = address(0x57A);
    address private constant P1 = address(0x9201);
    address private constant P2 = address(0x9202);

    uint256 private constant T0 = 1_700_000_000;
    /// A promoter id that was never registered: both sides should read 0, and neither reverts
    uint32 private constant GHOST_PID = 777_777;

    uint40 private START;
    uint40 private END;
    uint256 private mid;
    /// Second market: assetIdx = 1 and the creator bond bound to option 2, to catch "these two fields are always 0"
    uint256 private mid2;
    uint32 private pid1;
    uint32 private pid2;

    address private split;

    address[] private users;
    uint8[] private keys;
    uint32[] private pids;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    // ===== Fixture =====

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(STRANGER);

        vm.prank(P1);
        admin.registerPromoter();
        vm.prank(P2);
        admin.registerPromoter();
        pid1 = admin.promoterId(P1);
        pid2 = admin.promoterId(P2);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        _secondMarket();

        _buyIns();
        _bonds();

        split = _deploySplit();
        _fillKeySpace();
        _mirrorAll();
    }

    /// Builds the state through the real write paths: four buys (two options, two promoter ids, including a
    /// no-promoter key) plus one exit. Amounts and times are deliberately uneven so that every key's weight differs
    /// from every other's (non-degenerate).
    function _buyIns() private {
        vm.warp(T0 + 1 hours + 7);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_000e18, address(0), PayIn.STABLE);

        vm.warp(T0 + 2 hours + 11);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_500e18 + 3, P1, PayIn.STABLE);

        vm.warp(T0 + 3 hours + 13);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, 2_200e18 + 7, P2, PayIn.STABLE);

        vm.warp(T0 + 5 hours + 19);
        vm.prank(BOB);
        markets.buyIn(mid, 1, 700e18, P1, PayIn.STABLE);

        // One exit: gives um a subtraction, makes efroz / efrozP nonzero, and makes position P differ from the
        // amount bought
        vm.warp(T0 + 3 days);
        vm.prank(BOB);
        markets.exit(mid, 0, 0, 400e18, 0, PayOut(false, false));
    }

    /// Only OUTCOME can write the bond counters (`onlyOutcome`); the test pranks as the real Outcome and goes through
    /// Markets' own write path. `option == n` is the Void share (`depositBond` rejects only `option > m.n`).
    function _bonds() private {
        vm.prank(address(outcome));
        markets.bindCreatorBond(mid, 0);
        vm.prank(address(outcome));
        markets.depositBond(mid, BOB, 1, PayIn.STABLE);
        vm.prank(address(outcome));
        markets.depositBond(mid, BOB, 3, PayIn.STABLE);
        vm.prank(address(outcome));
        markets.depositBond(mid, CAROL, 1, PayIn.STABLE);
    }

    /// In the main market `assetIdx` and `creatorBondOption` are always 0, so comparing those two fields degenerates
    /// to `0 == 0`. This opens a second market with `assetIdx = 1` and the creator bond bound to option 2, so both
    /// fields are nonzero in at least one test and a wrong value in either one is caught.
    function _secondMarket() private {
        mid2 = createMarket(CREATOR, 1, START, END, 3);
        vm.prank(address(outcome));
        markets.bindCreatorBond(mid2, 2);
        vm.prank(address(outcome));
        markets.depositBond(mid2, CAROL, 2, PayIn.STABLE);
    }

    function _fillKeySpace() private {
        users.push(BOB);
        users.push(CAROL);
        users.push(CREATOR);
        users.push(STRANGER);
        keys.push(0);
        keys.push(1);
        keys.push(2);
        keys.push(3);
        pids.push(0);
        pids.push(pid1);
        pids.push(pid2);
        pids.push(GHOST_PID);
    }

    // ===== Deploy the via-IR MarketsSplit =====

    /// `vm.getCode` fetches the creation code and a real `create` deploys it: immutables are written into the runtime
    /// code at deployment, so `etch`ing the deployedBytecode would leave all 14 immutables at 0. `claimInputs` itself
    /// reads no immutable (its whole path makes no external call), but the constructor checks the `decimals` of the
    /// three tokens; only a real deployment shows this artifact can actually go on chain, and it also exercises the
    /// constructor arguments (12 of them). The constructor also runs `new MarketMath()`; the real deployment shows
    /// that step succeeds too.
    function _deploySplit() private returns (address a) {
        bytes memory cc = vm.getCode("out-ir-chk/MarketsSplit.sol/MarketsSplit.json");
        // 12 constructor arguments, encoded in three groups (legacy stack limit: a dozen-plus locals at once
        // hit Stack too deep)
        a = _create(
            bytes.concat(
                cc,
                abi.encode(
                    address(admin), address(factory), address(settlement), address(settlement), address(outcome)
                ),
                abi.encode(address(unrig), address(oracle), address(staking), address(conv)),
                abi.encode(address(stable), address(weth), true)
            )
        );
        assertTrue(a != address(0), "MarketsSplit deployment failed");
    }

    function _create(bytes memory blob) private returns (address) {
        return createFrom(blob);
    }

    // ===== Compute slots from the storage layout and seed them one by one =====

    /// `mapping(K => V)` at slot `p`: `m[k]` is at `keccak256(pad32(k) ‖ pad32(p))`
    function _mk(uint256 k, uint256 p) private pure returns (uint256) {
        return mk(k, p);
    }

    function _mkA(address k, uint256 p) private pure returns (uint256) {
        return mkA(k, p);
    }

    /// Copies one whole slot (packed structs are not split into bits: both sides use identical offsets, so copying
    /// the whole slot copies every field identically)
    function _cp(uint256 slot) private {
        cpSlot(address(markets), split, slot);
    }

    function _cpRun(uint256 base, uint256 n) private {
        cpRun(address(markets), split, base, n);
    }

    function _mirrorAll() private {
        _cp(S_MARKET_COUNT);
        _mirrorMarket(mid);
        _mirrorMarket(mid2);
    }

    function _mirrorMarket(uint256 m) private {
        _cpRun(_mk(m, S_MKT), N_MKT);
        _mirrorOpts(m);
        _mirrorPromo(m);
        _mirrorPerUser(m);
    }

    function _mirrorOpts(uint256 m) private {
        uint256 root = _mk(m, S_OPT);
        for (uint256 a; a < keys.length; ++a) {
            _cpRun(_mk(uint256(keys[a]), root), N_OPT);
        }
    }

    function _mirrorPromo(uint256 m) private {
        uint256 root = _mk(m, S_PROMO);
        for (uint256 a; a < keys.length; ++a) {
            uint256 byOpt = _mk(uint256(keys[a]), root);
            for (uint256 b; b < pids.length; ++b) {
                _cpRun(_mk(uint256(pids[b]), byOpt), N_PROMO);
            }
        }
    }

    function _mirrorPerUser(uint256 m) private {
        uint256 bsRoot = _mk(m, S_BOND_SHARES);
        for (uint256 a; a < keys.length; ++a) {
            _cp(_mk(uint256(keys[a]), bsRoot));
        }
        uint256 umRoot = _mk(m, S_UM);
        uint256 ubtRoot = _mk(m, S_USER_BOND_TOTAL);
        for (uint256 u; u < users.length; ++u) {
            _cp(_mkA(users[u], umRoot));
            _cp(_mkA(users[u], ubtRoot));
            _mirrorUserKeys(m, users[u]);
        }
    }

    function _mirrorUserKeys(uint256 m, address who) private {
        uint256 posByUser = _mkA(who, _mk(m, S_POS));
        uint256 ubsByUser = _mkA(who, _mk(m, S_USER_BOND_SHARES));
        for (uint256 a; a < keys.length; ++a) {
            _cp(_mk(uint256(keys[a]), ubsByUser));
            uint256 posByOpt = _mk(uint256(keys[a]), posByUser);
            for (uint256 b; b < pids.length; ++b) {
                _cpRun(_mk(uint256(pids[b]), posByOpt), N_POS);
            }
        }
    }

    // ===== Differential checks =====

    /// Calls both sides one after the other in the same transaction (same block.timestamp) and uses `record` /
    /// `accesses` to show that every slot either side actually read holds the same value on both sides, and that the
    /// two read-sets contain each other.
    function _both(address user, uint8 kind, uint8 key, uint32 pid)
        private
        returns (ClaimInputs memory a, ClaimInputs memory b)
    {
        (a, b) = _bothAt(mid, user, kind, key, pid);
    }

    function _bothAt(uint256 m, address user, uint8 kind, uint8 key, uint32 pid)
        private
        returns (ClaimInputs memory a, ClaimInputs memory b)
    {
        vm.record();
        a = markets.claimInputs(m, user, kind, key, pid);
        b = IMarkets(split).claimInputs(m, user, kind, key, pid);
        (bytes32[] memory rA,) = vm.accesses(address(markets));
        (bytes32[] memory rB,) = vm.accesses(split);
        _sameSeen(rA, rB);
    }

    function _sameSeen(bytes32[] memory rA, bytes32[] memory rB) private view {
        assertTrue(rA.length != 0, "read-set: Markets side read no slot at all; recording did not work");
        assertTrue(rB.length != 0, "read-set: MarketsSplit side read no slot at all; recording did not work");
        for (uint256 i; i < rA.length; ++i) {
            assertEq(
                vm.load(address(markets), rA[i]),
                vm.load(split, rA[i]),
                "read-set: a slot Markets read differs between the two sides (not seeded)"
            );
            assertTrue(_has(rB, rA[i]), "read-set: Markets read a slot that MarketsSplit did not");
        }
        for (uint256 i; i < rB.length; ++i) {
            assertEq(
                vm.load(address(markets), rB[i]),
                vm.load(split, rB[i]),
                "read-set: a slot MarketsSplit read differs between the two sides (not seeded)"
            );
            assertTrue(_has(rA, rB[i]), "read-set: MarketsSplit read a slot that Markets did not");
        }
    }

    function _has(bytes32[] memory arr, bytes32 s) private pure returns (bool) {
        for (uint256 i; i < arr.length; ++i) {
            if (arr[i] == s) return true;
        }
        return false;
    }

    /// Compares 18 fields of `ClaimInputs` one by one (every field except `earlyIn`)
    function _eq(ClaimInputs memory a, ClaimInputs memory b, string memory why) private pure {
        assertEq(a.creator, b.creator, string.concat(why, "/creator"));
        assertEq(uint256(a.assetIdx), uint256(b.assetIdx), string.concat(why, "/assetIdx"));
        assertEq(uint256(a.n), uint256(b.n), string.concat(why, "/n"));
        assertEq(uint256(a.endTime), uint256(b.endTime), string.concat(why, "/endTime"));
        assertEq(a.posPrincipal, b.posPrincipal, string.concat(why, "/posPrincipal"));
        assertEq(a.posWeight, b.posWeight, string.concat(why, "/posWeight"));
        assertEq(a.netOwed, b.netOwed, string.concat(why, "/netOwed"));
        assertEq(a.bondEntries, b.bondEntries, string.concat(why, "/bondEntries"));
        assertEq(a.bondSharesKey, b.bondSharesKey, string.concat(why, "/bondSharesKey"));
        assertEq(a.userBondShares, b.userBondShares, string.concat(why, "/userBondShares"));
        assertEq(a.userBondTotal, b.userBondTotal, string.concat(why, "/userBondTotal"));
        assertTrue(a.creatorBondBound == b.creatorBondBound, string.concat(why, "/creatorBondBound"));
        assertEq(uint256(a.creatorBondOption), uint256(b.creatorBondOption), string.concat(why, "/creatorBondOption"));
        assertTrue(a.hasPromo == b.hasPromo, string.concat(why, "/hasPromo"));
        assertTrue(a.finalizedReady == b.finalizedReady, string.concat(why, "/finalizedReady"));
        assertEq(a.promoDen, b.promoDen, string.concat(why, "/promoDen"));
        assertEq(a.promoNum, b.promoNum, string.concat(why, "/promoNum"));
        assertEq(a.promoWeight, b.promoWeight, string.concat(why, "/promoWeight"));
    }

    /// Finalizes: after `endTime`, finalize both options in use so `finalizedReady` turns from false to true; then
    /// seed the slots again
    function _finalizeAndRemirror() private {
        vm.warp(uint256(END) + 1 hours);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        _mirrorAll();
    }

    // ===== Precondition: the layout assumptions, checked again on chain =====

    /// Checks the slot numbers this test relies on against the two running contracts:
    /// the slot computed as `_mk(mid, S_MKT)` must actually decode to `creator` / `assetIdx` / `n` / `endTime`.
    /// If this is wrong (a top-level slot number off), every "equal" below degenerates into "both sides read 0".
    function test_layout_assumption_top_slots_and_packing() public view {
        bytes32 m0 = vm.load(address(markets), bytes32(_mk(mid, S_MKT)));
        assertEq(address(uint160(uint256(m0))), CREATOR, "M0 low 20 bytes should be creator");
        assertEq(uint256(uint8(uint256(m0) >> 160)), 0, "M0 offset 20 should be assetIdx = 0");
        assertEq(uint256(uint8(uint256(m0) >> 168)), 3, "M0 offset 21 should be n = 3");
        assertEq(uint256(uint40(uint256(m0) >> 176)), uint256(START), "M0 offset 22 should be startTime");
        assertEq(uint256(uint40(uint256(m0) >> 216)), uint256(END), "M0 offset 27 should be endTime");
        assertEq(vm.load(split, bytes32(_mk(mid, S_MKT))), m0, "slot already seeded the same on both sides");
        assertEq(vm.load(address(markets), bytes32(S_MARKET_COUNT)), bytes32(uint256(2)), "marketCount");
        // the um[mid][BOB] slot should hold exactly the value the REFUND branch reads
        assertEq(
            uint256(vm.load(address(markets), bytes32(_mkA(BOB, _mk(mid, S_UM))))),
            markets.claimInputs(mid, BOB, uint8(InputKind.REFUND), 0, 0).netOwed,
            "um slot number computed correctly"
        );
    }

    /// The via-IR artifact is what runs, and it is not the `Markets` bytecode
    function test_running_the_via_ir_artifact() public view {
        uint256 sz = split.code.length;
        log("[MarketsSplit] runtime code bytes =", sz);
        assertTrue(sz != 0, "MarketsSplit has no runtime code");
        assertLe(sz, 24_576, "EIP-170");
        assertTrue(
            keccak256(split.code) != keccak256(address(markets).code),
            "both sides run the same bytecode; the diff would be meaningless"
        );
    }

    // ===== Non-degeneracy control =====

    /// A split with no seeded slots: given the same inputs it must differ from Markets.
    /// This test shows that the equalities below are not "0 == 0" but compare real values.
    function test_non_degenerate_unseeded_split_differs() public {
        address bare = _deploySplit();
        ClaimInputs memory a = markets.claimInputs(mid, BOB, uint8(InputKind.POSITION_WIN), 0, pid1);
        ClaimInputs memory z = IMarkets(bare).claimInputs(mid, BOB, uint8(InputKind.POSITION_WIN), 0, pid1);
        assertTrue(a.creator == CREATOR && z.creator == address(0), "creator: set on one side only");
        assertTrue(a.posPrincipal != 0 && z.posPrincipal == 0, "posPrincipal: set on one side only");
        assertTrue(a.posWeight != 0 && z.posWeight == 0, "posWeight: set on one side only");
    }

    // ===== Differential checks for the five kinds =====

    function test_POSITION_WIN_no_promo_key() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.POSITION_WIN), 0, 0);
        assertTrue(a.posPrincipal != 0, "precondition: no-promoter key still has principal (partial exit)");
        assertTrue(a.posWeight != 0, "precondition: no-promoter key weight nonzero");
        _eq(a, b, "POSITION_WIN/pid=0");
    }

    function test_POSITION_WIN_promo_key() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.POSITION_WIN), 0, pid1);
        assertTrue(a.posPrincipal != 0, "precondition: promoter key has principal");
        assertTrue(a.posWeight != 0, "precondition: promoter key weight nonzero");
        _eq(a, b, "POSITION_WIN/pid=pid1");
    }

    /// BOB also has a pid1 key on option 1: same pid, different option, so the weights must differ (non-degenerate)
    function test_POSITION_WIN_same_pid_other_option() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.POSITION_WIN), 1, pid1);
        ClaimInputs memory o = markets.claimInputs(mid, BOB, uint8(InputKind.POSITION_WIN), 0, pid1);
        assertTrue(a.posWeight != 0 && a.posWeight != o.posWeight, "precondition: weights on the two options differ");
        _eq(a, b, "POSITION_WIN/opt=1");
    }

    /// `key >= m.n`: the `if (key < m.n)` branch is skipped and only the four M0 fields remain; no revert
    function test_POSITION_WIN_key_out_of_range_only_m0() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.POSITION_WIN), 3, pid1);
        assertEq(a.posPrincipal, 0, "out-of-range key should read 0");
        assertEq(uint256(a.n), 3, "M0 is still returned");
        _eq(a, b, "POSITION_WIN/key>=n");
    }

    /// Unregistered pid: reads 0 and does not revert (on both sides)
    function test_POSITION_WIN_ghost_pid() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.POSITION_WIN), 0, GHOST_PID);
        assertEq(a.posPrincipal, 0, "ghost pid should read 0");
        _eq(a, b, "POSITION_WIN/ghost");
    }

    function test_REFUND_basic() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.REFUND), 0, 0);
        assertTrue(a.netOwed != 0, "precondition: BOB's netOwed nonzero");
        _eq(a, b, "REFUND/bob");
        (ClaimInputs memory c, ClaimInputs memory d) = _both(CAROL, uint8(InputKind.REFUND), 0, 0);
        assertTrue(c.netOwed != 0 && c.netOwed != a.netOwed, "precondition: the two users' netOwed differ");
        _eq(c, d, "REFUND/carol");
    }

    function test_REFUND_stranger_reads_zero() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(STRANGER, uint8(InputKind.REFUND), 0, 0);
        assertEq(a.netOwed, 0, "never bought in, should be 0");
        _eq(a, b, "REFUND/stranger");
    }

    function test_BOND_creator_bound_option() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.BOND), 0, 0);
        assertTrue(a.bondEntries != 0, "precondition: bondEntries nonzero");
        assertTrue(a.bondSharesKey != 0, "precondition: option 0 has shares (the creator's)");
        assertTrue(a.creatorBondBound, "precondition: creator bond is bound");
        assertTrue(a.userBondTotal != 0, "precondition: BOB has posted bonds himself");
        _eq(a, b, "BOND/key=0");
    }

    function test_BOND_own_deposited_option() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.BOND), 1, 0);
        assertTrue(a.userBondShares != 0, "precondition: BOB has shares on option 1");
        assertTrue(a.bondSharesKey != a.userBondShares, "precondition: option total shares differ from BOB's own");
        _eq(a, b, "BOND/key=1");
    }

    /// `key == n` is the Void share: `if (key <= m.n)` still covers it, so the three bond fields are still returned
    function test_BOND_key_equals_n_void_share() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.BOND), 3, 0);
        assertEq(a.userBondShares, 1, "precondition: BOB posted one share on Void");
        _eq(a, b, "BOND/key==n");
    }

    /// `key > n`: those three fields are not returned, but `userBondTotal` / `creatorBond*` still are
    function test_BOND_key_greater_than_n() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, uint8(InputKind.BOND), 4, 0);
        assertEq(a.bondEntries, 0, "out of range: bondEntries not returned");
        assertEq(a.bondSharesKey, 0, "out of range: bondSharesKey not returned");
        assertTrue(a.userBondTotal != 0, "the three fields outside the range check are still returned");
        assertTrue(a.creatorBondBound, "the three fields outside the range check are still returned");
        _eq(a, b, "BOND/key>n");
    }

    function test_CREATOR_before_finalize() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(CREATOR, uint8(InputKind.CREATOR), 0, 0);
        assertTrue(a.hasPromo, "precondition: this market had a buy-in with a promoter");
        assertFalse(a.finalizedReady, "precondition: finalizedReady is false before finalizing");
        assertTrue(a.promoDen != 0, "precondition: the exit froze weight, so efroz and the denominator are nonzero");
        _eq(a, b, "CREATOR/before");
    }

    function test_CREATOR_after_finalize() public {
        _finalizeAndRemirror();
        (ClaimInputs memory a, ClaimInputs memory b) = _both(CREATOR, uint8(InputKind.CREATOR), 0, 0);
        assertTrue(a.finalizedReady, "precondition: both options in use are finalized");
        assertTrue(a.promoDen != 0 && a.promoNum != 0, "precondition: denominator and numerator both nonzero");
        assertTrue(a.promoNum < a.promoDen, "precondition: promoter numerator below the market-wide denominator");
        _eq(a, b, "CREATOR/after");
    }

    function test_REFERRAL_before_finalize() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(P1, uint8(InputKind.REFERRAL), 0, pid1);
        assertFalse(a.finalizedReady, "precondition: finalizedReady is false before finalizing");
        assertTrue(a.promoWeight != 0, "precondition: promoter weight nonzero");
        _eq(a, b, "REFERRAL/before");
    }

    function test_REFERRAL_after_finalize() public {
        _finalizeAndRemirror();
        (ClaimInputs memory a, ClaimInputs memory b) = _both(P1, uint8(InputKind.REFERRAL), 0, pid1);
        assertTrue(a.finalizedReady, "precondition: finalized");
        assertTrue(a.promoWeight != 0, "precondition: promoter weight nonzero");
        assertTrue(a.promoWeight < a.promoDen, "precondition: single-key weight below the market-wide denominator");
        _eq(a, b, "REFERRAL/after");
    }

    /// Another promoter id on the same market (pid2 on option 1): the same check with a different set of keys
    function test_REFERRAL_other_promoter_id() public {
        _finalizeAndRemirror();
        (ClaimInputs memory a, ClaimInputs memory b) = _both(P2, uint8(InputKind.REFERRAL), 1, pid2);
        assertTrue(a.promoWeight != 0, "precondition: pid2's weight on option 1 nonzero");
        _eq(a, b, "REFERRAL/pid2");
    }

    function test_REFERRAL_ghost_pid_reads_zero() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(P1, uint8(InputKind.REFERRAL), 0, GHOST_PID);
        assertEq(a.promoWeight, 0, "ghost pid's promoter weight should be 0");
        assertTrue(a.promoDen != 0, "denominator is still returned");
        _eq(a, b, "REFERRAL/ghost");
    }

    /// `kind >= 5`: none of the five branches runs and only M0 remains; no revert (as UnrigTypes documents for
    /// claimInputs)
    function test_unknown_kind_only_m0_no_revert() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _both(BOB, 9, 0, pid1);
        assertEq(a.creator, CREATOR, "M0 is still returned");
        assertEq(a.posPrincipal, 0, "an unknown kind should enter no branch");
        assertEq(a.netOwed, 0, "an unknown kind should enter no branch");
        assertEq(a.promoDen, 0, "an unknown kind should enter no branch");
        _eq(a, b, "kind=9");
    }

    /// A market that does not exist: both sides read 0, and neither reverts
    function test_missing_market_reads_zero_no_revert() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _bothAt(mid + 1_000, BOB, uint8(InputKind.POSITION_WIN), 0, 0);
        assertEq(a.creator, address(0), "a market that does not exist should read 0");
        assertEq(uint256(a.n), 0, "a market that does not exist should read 0");
        _eq(a, b, "ghost-market");
    }

    /// Pins, on the second market, `assetIdx` and `creatorBondOption`: the two fields that are always 0 in the main
    /// market.
    function test_second_market_asset_idx_and_bound_option() public {
        (ClaimInputs memory a, ClaimInputs memory b) = _bothAt(mid2, CAROL, uint8(InputKind.BOND), 2, 0);
        assertEq(uint256(a.assetIdx), 1, "precondition: the second market's assetIdx must be nonzero");
        assertEq(uint256(a.creatorBondOption), 2, "precondition: the bound option must be nonzero");
        assertTrue(a.creatorBondBound, "precondition: bound");
        assertTrue(a.bondSharesKey != 0 && a.userBondShares != 0, "precondition: non-degenerate");
        _eq(a, b, "mkt2/BOND");
        // same market, another kind: the four M0 fields are returned for every kind
        (ClaimInputs memory c, ClaimInputs memory d) = _bothAt(mid2, CAROL, uint8(InputKind.POSITION_WIN), 2, 0);
        assertEq(uint256(c.assetIdx), 1, "precondition: POSITION_WIN returns assetIdx too");
        _eq(c, d, "mkt2/POSITION_WIN");
    }

    /// After finalizing, run all five kinds again: every branch on one and the same state
    function test_all_five_kinds_after_finalize() public {
        _finalizeAndRemirror();
        (ClaimInputs memory a1, ClaimInputs memory b1) = _both(BOB, uint8(InputKind.POSITION_WIN), 0, pid1);
        _eq(a1, b1, "after/POSITION_WIN");
        (ClaimInputs memory a2, ClaimInputs memory b2) = _both(BOB, uint8(InputKind.REFUND), 0, 0);
        _eq(a2, b2, "after/REFUND");
        (ClaimInputs memory a3, ClaimInputs memory b3) = _both(CAROL, uint8(InputKind.BOND), 1, 0);
        _eq(a3, b3, "after/BOND");
        (ClaimInputs memory a4, ClaimInputs memory b4) = _both(CREATOR, uint8(InputKind.CREATOR), 0, 0);
        _eq(a4, b4, "after/CREATOR");
        (ClaimInputs memory a5, ClaimInputs memory b5) = _both(P2, uint8(InputKind.REFERRAL), 1, pid2);
        _eq(a5, b5, "after/REFERRAL");
        assertTrue(a1.posWeight != 0 && a2.netOwed != 0 && a3.userBondShares != 0, "precondition: non-degenerate");
        assertTrue(a4.promoNum != 0 && a5.promoWeight != 0, "precondition: non-degenerate");
    }
}
