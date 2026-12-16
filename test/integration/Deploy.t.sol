// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {DeployOne} from "../base/DeployOne.sol";
import {Deployer} from "../base/BatchDeployer.sol";
import {DeployVerifier, Cfg, Manifest} from "../base/DeployCheck.sol";
import {OpScan} from "../base/OpcodeScan.sol";
import {WhitePaperClause} from "../base/WhitePaperClause.sol";
import {Admin} from "../../src/Admin.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {Staking} from "../../src/Staking.sol";
import {Token} from "../../src/Token.sol";
import {RolesNotDistinct, ZeroAddress, BadPeriod} from "../../src/interfaces/UnrigErrors.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {Entry, PayIn, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";

// ===== Stand-ins for the counterexamples =====

/// Any contract, only used to take up a nonce
contract Probe {
    uint256 public x;
}

/// Positive control: really contains `DELEGATECALL`
contract HasDelegatecall {
    function boom(address t, bytes calldata d) external returns (bool ok) {
        (ok,) = t.delegatecall(d);
    }
}

/// Positive control: really contains `SELFDESTRUCT`
contract HasSelfdestruct {
    function boom(address payable t) external {
        selfdestruct(t);
    }
}

/// Positive control: really contains `CALLCODE` (Solidity 0.8 has no high-level syntax for it, so this uses Yul)
contract HasCallcode {
    function boom(address t) external returns (uint256 r) {
        assembly {
            r := callcode(gas(), t, 0, 0, 0, 0, 0)
        }
    }
}

/// Negative control: one `PUSH32` immediate contains `0xF4`, `0xF2` and `0xFF`.
/// They are data, not opcodes, and must not be flagged.
contract Push32Data {
    bytes32 public constant K = 0xa1f4b2f2c3ffd4e5a1f4b2f2c3ffd4e5a1f4b2f2c3ffd4e5a1f4b2f2c3ffd4e5;

    function k() external pure returns (bytes32) {
        return K;
    }
}

/// Positive control: really reads storage with the EIP-1967 implementation slot as the operand
contract Eip1967Reader {
    function impl() external view returns (address a) {
        assembly {
            a := sload(0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)
        }
    }
}

/// Stand-in that has `renounceOwnership`
contract RenounceStub {
    function renounceOwnership() external {}
}

/// Stand-in for a Settlement that has a `STAKING()` getter
contract StakingGetterStub {
    function STAKING() external pure returns (address) {
        return address(0);
    }
}

/// A manifest with `claims` moved to the end
contract ManifestMovedClaims {
    function manifest() external view returns (uint32 minterIndex, Entry[] memory es) {
        es = new Entry[](18);
        bytes32[18] memory n = [
            bytes32("token"),
            "admin",
            "markets",
            "factory",
            "settlement",
            "outcome",
            "voting",
            "staking",
            "stakeLedger",
            "oracle",
            "converter",
            "umaAdapter0",
            "lens",
            "lens.markets",
            "lens.stake",
            "earlyRewards",
            "ecosystemFund",
            "claims"
        ];
        for (uint256 i = 0; i < 18; ++i) {
            es[i] = Entry(n[i], address(this));
        }
        minterIndex = 0;
    }
}

/// Deployment checklist (the checks that can run locally), with counterexamples.
///
/// The fixture is `test/base/DeployOne.sol`: it deploys the whole batch in nonce-table order and stops right after
/// deployment, without creating any market. The `Live.sol` setup cannot be used here: its order is not the
/// nonce-table order, and its setUp already breaks preconditions such as `marketCount == 0`.
///
/// Layout: the single-contract layout, nothing split. So in the manifest `claims` has the same address as
/// `settlement`, `stakeLedger` the same as `staking`, only one `src/Lens.sol` is deployed, and `lens.markets` and
/// `lens.stake` are both that Lens.
///
/// Positive and negative tests in pairs (at least one of each per check; breaking any single item must make the
/// script fail): the checks live in `DeployVerifier` and revert with `CheckFailed(id)`. Each negative test breaks one
/// field and compares the full revert data, so it verifies that this particular check is the one that failed.
///
/// Expected values are never read from the contracts under test.
contract DeployTest is TestBase, DeployOne {
    function setUp() public {
        vmD.warp(1_700_000_000);
        deployBatch();
    }

    function _expect(bytes32 id) internal {
        vmD.expectRevert(abi.encodeWithSelector(DeployVerifier.CheckFailed.selector, id));
    }

    // ===== 1. D group: predicted addresses and the deployer =====

    /// Every contract's actual address == its predicted address.
    /// The nonce table assumes an EOA deployer (nonce starting at 0). The deployer here is a contract, and under
    /// EIP-161 a contract starts with nonce 1, so `n` in the table is `n + 1` here.
    function test_addresses_match_nonce_table() public view {
        address d = address(deployer);
        address[14] memory got = [
            address(unrig),
            address(oracle),
            address(admin),
            address(conv),
            address(markets),
            address(factory),
            address(settlement),
            address(outcome),
            address(uma),
            address(voting),
            address(staking),
            address(lens),
            address(earlyRewards),
            address(ecoFund)
        ];
        for (uint256 i = 0; i < 14; ++i) {
            assertEq(got[i], pre[i], "actual address != predicted address");
            assertEq(got[i], computeCreateAddress(d, uint64(i + 1)), "must also match the address recomputed via RLP");
            assertTrue(got[i].code.length > 0, "non-degeneracy precondition: every predicted address has code");
        }
        // The deployer sent nothing else during the batch: its nonce advanced by exactly 14
        assertEq(uint256(vmD.getNonce(d)), 15, "deployer nonce = 1 + 14");
    }

    /// The deployer sends any extra transaction midway, shifting the nonce → the prediction must fail
    function test_nonce_shift_breaks_prediction() public {
        Deployer d = new Deployer();
        address want = computeCreateAddress(address(d), 1);
        d.deploy(type(Probe).creationCode); // one unplanned deployment
        address got = d.deploy(type(Probe).creationCode);
        assertTrue(got != want, "after the shift the address must not match");
        assertEq(got, computeCreateAddress(address(d), 2), "shifted by exactly one");
    }

    /// The deployer is not the owner of any contract and holds none of the four tokens (DAI, WETH, USDC, $UNRIG).
    function test_deployer_owns_and_holds_nothing() public view {
        ver.checkD(cfg(), man());
        // Not just "does not revert": both owners really are the multisigs from the config
        assertEq(unrig.owner(), TOKEN_OWNER, "Token owner is the multisig");
        assertEq(admin.owner(), ADMIN_OWNER, "Admin owner is the multisig");
        assertTrue(TOKEN_OWNER != address(deployer) && ADMIN_OWNER != address(deployer), "neither is the deployer");
    }

    /// Token owner set to the deployer → must fail
    function test_deployer_is_owner() public {
        Manifest memory m = man();
        m.deployer = unrig.owner(); // equivalent to "the owner is the deployer"
        _expect("D-1.tokenOwner");
        ver.checkD(cfg(), m);
    }

    /// The deployer still holds a protocol token → must fail
    function test_deployer_holds_token() public {
        Manifest memory m = man();
        m.deployer = address(ecoFund); // the Ecosystem Fund: of the four tokens only $UNRIG is nonzero (2.5B)
        _expect("D-1.unrig");
        ver.checkD(cfg(), m);
    }

    // ===== 2. Opcode scan =====

    function _all() internal view returns (address[14] memory a) {
        a = [
            address(unrig),
            address(oracle),
            address(admin),
            address(conv),
            address(markets),
            address(factory),
            address(settlement),
            address(outcome),
            address(uma),
            address(voting),
            address(staking),
            address(lens),
            address(earlyRewards),
            address(ecoFund)
        ];
    }

    /// The runtime code of all 14 contracts has no `DELEGATECALL` / `CALLCODE` / `SELFDESTRUCT`
    function test_opcode_scan_clean() public view {
        address[14] memory a = _all();
        for (uint256 i = 0; i < 14; ++i) {
            bytes memory code = a[i].code;
            OpScan.Report memory r = OpScan.scan(code);
            assertEq(uint256(r.hitOp), 0, "scan found a forbidden opcode");
            // Non-degeneracy precondition: instructions were really parsed, and the boundary is in a sensible place
            assertTrue(r.ops > 100, "precondition: parsed instruction count must not be 0");
            assertTrue(r.codeEnd <= code.length, "precondition: code section within bounds");
            if (r.codeEnd < code.length) {
                // solc separates the code section from the data section with INVALID (0xFE); the two criteria
                // corroborate each other
                assertEq(uint256(uint8(code[r.codeEnd])), 0xFE, "precondition: boundary byte should be INVALID");
            }
        }
    }

    /// None of the three EIP-1967 slots appears in the runtime code
    function test_no_eip1967_slots() public {
        address[14] memory a = _all();
        bytes32[3] memory slots = [OpScan.slot1967Implementation(), OpScan.slot1967Admin(), OpScan.slot1967Beacon()];
        for (uint256 i = 0; i < 14; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                assertFalse(OpScan.pushesWord(a[i].code, slots[j]), "hit an EIP-1967 slot");
            }
        }
        // Positive control: a contract that really reads the slot must be caught
        Eip1967Reader r = new Eip1967Reader();
        assertTrue(
            OpScan.pushesWord(address(r).code, OpScan.slot1967Implementation()), "positive control: slot read flagged"
        );
        // The slot values really are the three derived from the EIP-1967 text
        assertEq(
            OpScan.slot1967Implementation(),
            0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc,
            "implementation slot"
        );
        assertEq(
            OpScan.slot1967Admin(), 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103, "admin slot"
        );
        assertEq(
            OpScan.slot1967Beacon(), 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50, "beacon slot"
        );
    }

    /// Positive controls: inserting a `delegatecall` (or `selfdestruct`, `callcode`) must be flagged
    function test_positive_controls() public {
        assertEq(uint256(OpScan.scan(address(new HasDelegatecall()).code).hitOp), 0xF4, "DELEGATECALL");
        assertEq(uint256(OpScan.scan(address(new HasSelfdestruct()).code).hitOp), 0xFF, "SELFDESTRUCT");
        assertEq(uint256(OpScan.scan(address(new HasCallcode()).code).hitOp), 0xF2, "CALLCODE");
    }

    /// Negative control: `0xF4` inside `PUSH32` data must not be flagged
    function test_negative_control_push32_data() public {
        bytes memory code = address(new Push32Data()).code;
        // Precondition: the three bytes really are in the code, otherwise this test is just 0 == 0
        assertTrue(_rawHas(code, 0xF4), "precondition: immediate contains 0xF4");
        assertTrue(_rawHas(code, 0xF2), "precondition: immediate contains 0xF2");
        assertTrue(_rawHas(code, 0xFF), "precondition: immediate contains 0xFF");
        assertEq(uint256(OpScan.scan(code).hitOp), 0, "negative control: data is not an opcode");
    }

    /// An opcode scan that only skips PUSH immediates flags the clean `Staking`.
    ///
    /// Skipping PUSH immediates is not enough: a data section follows the code section.
    /// `Staking`'s data section is `fe 5d42d5c795ff8d93…` (one 32-byte constant), and the literal scan reads the
    /// `0xff` after `5d42d5c795` as `SELFDESTRUCT`.
    function test_literal_version_false_positives_on_staking() public view {
        bytes memory code = address(staking).code;
        (uint8 naive, uint256 at) = OpScan.scanPushOnly(code);
        assertEq(uint256(naive), 0xFF, "the literal scan reports SELFDESTRUCT on Staking");
        OpScan.Report memory r = OpScan.scan(code);
        assertTrue(at >= r.codeEnd, "that byte is in the data section, not code");
        assertEq(uint256(r.hitOp), 0, "the boundary-aware scan: clean");
        // The data section really is a constant pool, not code
        assertEq(uint256(uint8(code[r.codeEnd])), 0xFE, "data section starts with INVALID");
        assertEq(code.length - r.codeEnd, 33, "Staking's data section = 1 + one 32-byte constant");
    }

    function _rawHas(bytes memory code, uint8 b) internal pure returns (bool) {
        for (uint256 i = 0; i < code.length; ++i) {
            if (uint8(code[i]) == b) return true;
        }
        return false;
    }

    // ===== 3. Absent selectors =====

    /// Token / Admin have no `renounceOwnership()`;
    /// Markets has no `MATH()` and none of the seven old selectors;
    /// Settlement has no `STAKING()`
    function test_selectors_absent() public {
        bytes4 renounce = bytes4(keccak256("renounceOwnership()"));
        assertEq(uint32(renounce), uint32(0x715018a6), "selector computation self-check");
        assertFalse(OpScan.pushesSelector(address(unrig).code, renounce), "Token");
        assertFalse(OpScan.pushesSelector(address(admin).code, renounce), "Admin");
        // Positive control: a contract that has it must be caught by the scan
        assertTrue(
            OpScan.pushesSelector(address(new RenounceStub()).code, renounce), "renounceOwnership stub is flagged"
        );
        // Calling it must revert
        (bool ok,) = address(unrig).call(abi.encodeWithSelector(renounce));
        assertFalse(ok, "calling renounceOwnership on Token must revert");
        (ok,) = address(admin).call(abi.encodeWithSelector(renounce));
        assertFalse(ok, "calling renounceOwnership on Admin must revert");

        // MATH() and the seven old external selectors
        assertFalse(OpScan.pushesSelector(address(markets).code, bytes4(keccak256("MATH()"))), "MATH");
        string[7] memory old =
            ["tau()", "heat()", "betStep()", "sync()", "finalizeStep()", "profitWeight()", "promoWeight()"];
        for (uint256 i = 0; i < 7; ++i) {
            assertFalse(OpScan.pushesSelector(address(markets).code, bytes4(keccak256(bytes(old[i])))), "old selector");
        }

        // Settlement has no STAKING()
        bytes4 stk = bytes4(keccak256("STAKING()"));
        assertFalse(OpScan.pushesSelector(address(settlement).code, stk), "not in the dispatcher");
        (ok,) = address(settlement).staticcall(abi.encodeWithSelector(stk));
        assertFalse(ok, "eth_call must revert");
        // Positive control
        assertTrue(OpScan.pushesSelector(address(new StakingGetterStub()).code, stk), "STAKING() stub is flagged");
        // It does exist on Markets and Staking, which shows the scan does not always return false
        assertTrue(
            OpScan.pushesSelector(address(markets).code, stk), "non-degeneracy precondition: Markets has STAKING()"
        );
    }

    /// Records runtime code sizes.
    ///
    /// In the single-contract layout (nothing split) three contracts exceed the EIP-170 hard limit of 24,576 bytes
    /// and cannot be deployed on mainnet at all. They deploy locally only because Foundry does not enforce that
    /// limit; on a real chain three rows of the unsplit nonce table would fail.
    /// This test pins only the classification (which contracts are over the limit), not exact byte counts, which
    /// change with every code edit.
    function test_code_sizes() public view {
        // Over EIP-170
        assertTrue(address(markets).code.length > 24_576, "single-contract layout: Markets exceeds EIP-170");
        assertTrue(address(staking).code.length > 24_576, "single-contract layout: Staking exceeds EIP-170");
        assertTrue(address(lens).code.length > 24_576, "unsplit Lens exceeds EIP-170");
        // Markets is also over the 20 KB warning line
        assertTrue(address(markets).code.length > 20_480, "Markets is over the 20 KB warning line");
        // The other eleven are within the limit
        address[14] memory a = _all();
        for (uint256 i = 0; i < 14; ++i) {
            if (a[i] == address(markets) || a[i] == address(staking) || a[i] == address(lens)) continue;
            assertLe(a[i].code.length, 24_576, "EIP-170: runtime code must not exceed 24,576 bytes");
            assertTrue(a[i].code.length > 0, "non-degeneracy precondition: code was actually read");
        }
    }

    // ===== 4. Positive and negative tests by group =====

    /// T group (`checkT`)
    function test_token_group() public view {
        ver.checkT(cfg(), man());
        // The four numbers from WP Ch.6, "Total Supply and Issuance", also pinned directly (not just "did not revert")
        assertEq(unrig.HARD_CAP(), 50_000_000_000e18, "hard cap 50B");
        assertEq(unrig.MARKET_MINT_CAP(), 42_500_000_000e18, "market minting 42.5B");
        assertEq(unrig.EARLY_REWARDS_CAP(), 5_000_000_000e18, "Early Rewards 5B");
        assertEq(unrig.ECOSYSTEM_FUND_SUPPLY(), 2_500_000_000e18, "Ecosystem Fund 2.5B");
        assertEq(
            unrig.totalSupply(),
            2_500_000_000e18,
            "right after deploy: total supply = the Ecosystem Fund's 2.5B, no other premint"
        );
        assertEq(unrig.balanceOf(address(ecoFund)), 2_500_000_000e18, "all 2.5B held by the Ecosystem Fund");
        assertEq(unrig.genesisMinter(), address(markets), "genesis minter is this version's Markets");
    }

    /// Ecosystem Fund and Early Rewards addresses swapped in the manifest → must fail
    function test_fund_early_swapped() public {
        Manifest memory m = man();
        (m.ecosystemFund, m.earlyRewards) = (m.earlyRewards, m.ecosystemFund);
        _expect("T-3.ecosystemFund");
        ver.checkT(cfg(), m);
    }

    /// A rogue Admin is caught by the first check in `checkK` (the Admin that Markets points to must be the one in
    /// the manifest); only admin is changed in the manifest, everything else is valid.
    function test_rogue_admin_rejected() public {
        Admin rogue = new Admin(ADMIN_OWNER, TREASURY, TEAM, address(uma));
        vmD.prank(ADMIN_OWNER);
        rogue.setNewMarketsStopped(true);
        Manifest memory m = man();
        m.admin = address(rogue);
        _expect("K-1.admin");
        ver.checkK(cfg(), m);
    }

    /// A different Token fails the wiring check (`st.TOKEN() == man.token`: the real Staking points to the real
    /// Token).
    function test_rogue_token_rejected() public {
        Token rogue = new Token(TOKEN_OWNER, FUND0, TREASURY, address(markets));
        Manifest memory m = man();
        m.token = address(rogue);
        _expect("C-3.token");
        ver.checkC(cfg(), m, address(0));
    }

    /// A group (`checkA`)
    function test_admin_group() public view {
        ver.checkA(cfg(), man());
    }

    /// After release.
    /// Order: every check passes → the multisig resumes new market creation → at that moment there is still no
    /// market.
    function test_release_after_checks_are_green() public {
        ver.checkA(cfg(), man());
        assertTrue(admin.newMarketsStopped(), "new markets are stopped while the checks run");
        vmD.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        ver.checkAfterRelease(cfg(), man());
        assertEq(markets.marketCount(), 0, "no market exists at the moment of release");
    }

    /// Positive control (1): running the after-release check before release ⟹ must fail.
    function test_positive_control_not_released_yet() public {
        _expect("R-1.released");
        ver.checkAfterRelease(cfg(), man());
    }

    /// Positive control (2): someone has already created a market at release ⟹ must fail.
    /// Without this test, the check would always pass in a world where marketCount is always 0.
    function test_positive_control_market_exists_at_release() public {
        vmD.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        _createOneMarket();
        assertEq(markets.marketCount(), 1, "precondition: a market really was created");
        _expect("R-1.marketCount");
        ver.checkAfterRelease(cfg(), man());
    }

    /// Creates a real market in this fixture: fund the creator, approve the Converter, create with 2 options.
    /// The approval goes to `conv`, not `markets`, as in `Live.fund` (entry goes through the Converter).
    function _createOneMarket() internal returns (uint256 mid) {
        address creator = address(0xC0DE);
        fund(creator, 10_000e18);
        vmD.prank(creator);
        stable.approve(address(conv), type(uint256).max);
        string[] memory labels = new string[](2);
        labels[0] = "A";
        labels[1] = "B";
        vmD.prank(creator);
        mid = factory.createMarket(
            0,
            uint40(block.timestamp + 1 days),
            uint40(block.timestamp + 8 days),
            "2c-ii probe",
            "positive control for R-1.marketCount",
            labels,
            PayIn.STABLE,
            MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
        );
    }

    /// K group (`checkK`). Creation fee and bond per WP Ch.3.
    function test_markets_group() public view {
        ver.checkK(cfg(), man());
        assertEq(markets.CREATE_FEE(), 50e18, "creation fee 50");
        assertEq(markets.BOND(), 100e18, "bond 100 each");
        assertEq(markets.marketCount(), 0, "no market right after deploy");
        assertEq(markets.CLAIMS(), markets.SETTLEMENT(), "unsplit: CLAIMS == SETTLEMENT");
    }

    /// Markets' `CLAIMS` points to Outcome → must fail
    function test_claims_points_elsewhere() public {
        Manifest memory m = man();
        m.claims = address(outcome);
        _expect("K-2.claims");
        ver.checkK(cfg(), m);
    }

    /// `NATIVE_WRAP()` reads false on chain → must fail. There is no `nativeWrap` config field. A check that only
    /// compares against the config value would pass when the config is also false; this one checks the literal true.
    function test_native_wrap_false() public {
        vmD.mockCall(address(markets), abi.encodeWithSignature("NATIVE_WRAP()"), abi.encode(false));
        _expect("K-5.nativeWrap");
        ver.checkK(cfg(), man());
    }

    /// Same, for the V group check
    function test_native_wrap_false_caught_by_converter_check() public {
        vmD.mockCall(address(markets), abi.encodeWithSignature("NATIVE_WRAP()"), abi.encode(false));
        _expect("V-2.nativeWrap");
        ver.checkV(cfg(), man());
    }

    /// S / O / U group (`checkS`)
    function test_settlement_outcome_uma_group() public view {
        ver.checkS(cfg(), man());
        assertEq(uma.IDENTIFIER(), bytes32("ASSERT_TRUTH2"), "mainnet identifier");
        assertEq(uint256(uma.LIVENESS()), 7200, "LIVENESS = 7200, not scaled by SCALE");
    }

    /// Settlement's (or Claims') `CONVERTER` differs from Markets' → must fail
    function test_claims_converter_differs() public {
        Manifest memory m = man();
        m.converter = address(0xC0FFEE);
        _expect("S-2.manifest");
        ver.checkS(cfg(), m);
    }

    /// `LIVENESS = 3600` → must fail
    function test_liveness_3600() public {
        UmaAdapter rogue =
            new UmaAdapter(address(oo), address(weth), address(outcome), address(markets), CFG_IDENTIFIER, 3600);
        Manifest memory m = man();
        m.umaAdapter0 = address(rogue);
        _expect("U-3.liveness");
        ver.checkS(cfg(), m);
    }

    /// Counterexample: identifier without the trailing 2 (the test fixture `Live.sol` uses exactly this value)
    /// → must fail
    function test_identifier_missing_suffix() public {
        Cfg memory c = cfg();
        c.identifier = "ASSERT_TRUTH";
        _expect("U-2.identifier");
        ver.checkS(c, man());
    }

    /// C group (`checkC`)
    function test_voting_staking_group() public view {
        ver.checkC(cfg(), man(), address(0));
        assertEq(voting.ORIGIN(), 0, "U0 = 0");
    }

    /// `MINTER_INDEX` off by one → must fail
    function test_minter_index_off_by_one() public {
        Cfg memory c = cfg();
        c.minterIndex = 1;
        _expect("Q-1.minterIndex");
        ver.checkQ(c, man());
    }

    /// V / P group (`checkV`)
    function test_converter_oracle_group() public view {
        ver.checkV(cfg(), man());
        assertEq(uint256(oracle.TWAP_WINDOW()), 1800, "TWAP window 30 minutes");
        assertEq(oracle.MAX_STALENESS(), 7200, "staleness threshold 7200");
        (uint8 su, uint8 sc,,) = oracle.sourceStatus();
        assertEq(uint256(su), 0, "Uniswap source OK");
        assertEq(uint256(sc), 0, "Chainlink source OK");
    }

    /// `TWAP_WINDOW = 3600` → must fail
    function test_twap_window_3600() public {
        Cfg memory c = cfg();
        c.twapWindow = 3600;
        _expect("P-1.twapWindow");
        ver.checkV(c, man());
    }

    /// Chainlink source already stale at deploy → must fail
    function test_chainlink_stale() public {
        vmD.warp(block.timestamp + CFG_MAX_STALENESS + 1);
        _expect("P-3.chainlink");
        ver.checkV(cfg(), man());
    }

    /// PSM address hand-written as an old PSM → must fail
    function test_wrong_psm() public {
        Cfg memory c = cfg();
        c.psm = address(0xDEAD);
        _expect("V-2.psm");
        ver.checkV(c, man());
    }

    /// Q group (`checkQ`)
    function test_lens_manifest_group() public view {
        ver.checkQ(cfg(), man());
        (, Entry[] memory es) = lens.manifest();
        assertEq(es.length, 18, "18 names");
        assertEq(es[5].name, bytes32("claims"), "position 6 is claims");
        assertEq(es[5].a, address(settlement), "unsplit: claims == settlement");
        assertEq(es[13].a, address(lens), "lens is itself");
        assertEq(es[14].a, address(lens), "unsplit: lens.markets == lens");
    }

    /// Manifest name table with `claims` moved to the end → must fail
    function test_manifest_claims_moved() public {
        Manifest memory m = man();
        m.lens = address(new ManifestMovedClaims());
        _expect("Q-1.name");
        ver.checkQ(cfg(), m);
    }

    /// A name in the manifest points to a different address → must fail
    function test_manifest_address_wrong() public {
        Manifest memory m = man();
        m.markets = address(0xBAD);
        _expect("Q-2.markets");
        ver.checkQ(cfg(), m);
    }

    // ===== 5. Embedded whitepaper text =====

    /// `keccak256(PROTOCOL_CLAUSE()) == keccak256(the three clause lines joined by LF, as UTF-8)`, from
    /// WP Ch.8, "When Void Must Be Selected". The expected value is the three lines of original text embedded in
    /// `WhitePaperClause`, not a precomputed hash.
    function test_protocol_clause_matches_whitepaper() public view {
        bytes memory want = WhitePaperClause.clause();
        assertEq(want.length, 1021, "three clause lines + two LFs = 1,021 bytes");
        assertEq(WhitePaperClause.clauseLine1().length, 101, "Standard Protocol Clause line");
        assertEq(WhitePaperClause.clauseLine2().length, 370, "Category A line");
        assertEq(WhitePaperClause.clauseLine3().length, 548, "Category B line");
        bytes memory got = outcome.PROTOCOL_CLAUSE();
        assertEq(got.length, want.length, "length");
        assertEq(keccak256(got), keccak256(want), "byte-identical");
    }

    /// Joined with CRLF, or one space missing → must fail
    function test_clause_crlf_or_missing_space() public view {
        bytes32 onchain = keccak256(outcome.PROTOCOL_CLAUSE());
        bytes memory crlf = bytes.concat(
            WhitePaperClause.clauseLine1(),
            hex"0d0a",
            WhitePaperClause.clauseLine2(),
            hex"0d0a",
            WhitePaperClause.clauseLine3()
        );
        assertEq(crlf.length, 1023, "CRLF version is two bytes longer");
        assertTrue(keccak256(crlf) != onchain, "CRLF-joined text must not match");
        // One space missing: turn the " apply." at the end of the first line into "apply."
        bytes memory l1 = WhitePaperClause.clauseLine1();
        bytes memory short_ = new bytes(l1.length - 1);
        uint256 cut = l1.length - 7; // index of the space before "apply."
        for (uint256 i = 0; i < short_.length; ++i) {
            short_[i] = l1[i < cut ? i : i + 1];
        }
        assertEq(uint256(uint8(l1[cut])), 0x20, "precondition: the removed byte really is a space");
        bytes memory missing =
            bytes.concat(short_, hex"0a", WhitePaperClause.clauseLine2(), hex"0a", WhitePaperClause.clauseLine3());
        assertTrue(keccak256(missing) != onchain, "text with one space missing must not match");
    }

    // ===== 6. Pinned facts =====

    /// Admin has no `MARKETS()`; this test pins that it really is absent.
    function test_admin_has_no_markets_getter() public view {
        (bool ok, bytes memory ret) = address(admin).staticcall(abi.encodeWithSignature("MARKETS()"));
        assertFalse(ok, "Admin has no MARKETS()");
        assertEq(ret.length, 0, "the function does not exist, rather than existing and reverting");
        assertFalse(
            OpScan.pushesSelector(address(admin).code, bytes4(keccak256("MARKETS()"))), "not in the dispatcher either"
        );
        // Non-degeneracy precondition: the same selector does exist elsewhere
        assertTrue(OpScan.pushesSelector(address(settlement).code, bytes4(keccak256("MARKETS()"))), "precondition");
    }

    /// "Treasury and team at the same address, or either one zero": these broken configurations are stopped by the
    /// constructor guards. It is also an on-chain invariant, not just the configuration at deploy time: both
    /// addresses are `immutable` and no function can change them.
    function test_blocked_by_constructor() public {
        vmD.expectRevert(RolesNotDistinct.selector);
        new Admin(ADMIN_OWNER, TREASURY, TREASURY, address(uma));
        vmD.expectRevert(ZeroAddress.selector);
        new Admin(ADMIN_OWNER, address(0), TEAM, address(uma));
        // Both addresses are `immutable` ⟹ the guard holds for the contract's whole lifetime.
        // The criterion is at compile level (the selector is not in the runtime code), not "calling it reverts".
        bytes memory ac = address(admin).code;
        assertFalse(OpScan.pushesSelector(ac, bytes4(keccak256("setTreasury(address)"))), "no setTreasury");
        assertFalse(OpScan.pushesSelector(ac, bytes4(keccak256("setTeam(address)"))), "no setTeam");
        // Non-degeneracy precondition: the same scan does find an owner entry point that exists
        assertTrue(
            OpScan.pushesSelector(ac, bytes4(keccak256("setNewMarketsStopped(bool)"))),
            "precondition: the scan finds an entry point that exists"
        );
        assertTrue(admin.team() != admin.treasury(), "treasury != team is an invariant: immutable, so it always holds");
    }
}
