// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";
import {MockERC1271Signer, MockReentrantSigner} from "./helpers/RegistryMocks.sol";

/// @dev Relayed (*WithSig) administration, ERC-1271 smart-account treasuries and return-bomb resistance.
contract TreasuryTransferPolicyRegistryRelayTest is RegistryTestBase {
    MockERC1271Signer internal acct; // smart-account treasury owned by `treasury`'s key
    address internal acctAddr;

    function setUp() public override {
        super.setUp();
        acct = new MockERC1271Signer(treasury);
        acctAddr = address(acct);
    }

    // ------------------------------------------------------------ action table helpers
    // idx: 0 configure, 1 setEnabled, 2 setRoute, 3 syncSigners, 4 pause, 5 bump.
    // variant `b` flips one parameter so a signature over variant A does not authorize variant B.

    function _cfgFor(bool b) internal pure returns (R.PolicyConfigInput memory c) {
        c = _cfg();
        c.enabled = false;
        if (b) c.dualApprovalThresholdUsdCents += 1;
    }

    function _p(uint8 a, bool b) internal view returns (bytes memory) {
        if (a == 0) return abi.encode(_cfgFor(b));
        if (a == 1) return abi.encode(!b);
        if (a == 2) return abi.encode(ROUTE, !b);
        if (a == 3) return abi.encode(_one(signers[0], b ? 6 : 5));
        return "";
    }

    function _exec(uint8 a, bool b, address t, uint256 e, bytes32 n, uint64 dl, bytes memory sig) internal {
        if (a == 0) {
            reg.configurePolicyWithSig(t, _cfgFor(b), e, n, dl, sig);
        } else if (a == 1) {
            reg.setEnabledWithSig(t, !b, e, n, dl, sig);
        } else if (a == 2) {
            reg.setRouteCommitmentWithSig(t, ROUTE, !b, e, n, dl, sig);
        } else if (a == 3) {
            reg.syncSignerWeightsWithSig(t, _one(signers[0], b ? 6 : 5), e, n, dl, sig);
        } else if (a == 4) {
            reg.pauseTransfersWithSig(t, e, n, dl, sig);
        } else {
            reg.bumpPolicyEpochWithSig(t, e, n, dl, sig);
        }
    }

    /// @dev Signs params variant `sb` and relays params variant `cb` at the given envelope.
    function _relay(uint8 a, bool sb, bool cb, address t, uint256 e, bytes32 n, uint64 dl) internal {
        bytes memory sig = _adminSig(treasuryPk, t, R.AdminAction(a), _p(a, sb), e, n, dl);
        vm.prank(relayer);
        _exec(a, cb, t, e, n, dl, sig);
    }

    function _ok(uint8 a, address t, bytes32 n) internal {
        _relay(a, false, false, t, _epoch(t), n, _dl());
    }

    /// @dev Prepares a treasury via relayed actions only: 2 signers, route, configured but disabled.
    function _prepare(address t) internal {
        R.SignerWeightUpdate[] memory u = _updates(2, 1);
        uint256 e = _epoch(t);
        bytes32 n = bytes32(uint256(9001));
        uint64 dl = _dl();
        bytes memory sig = _adminSig(treasuryPk, t, R.AdminAction.SyncSignerWeights, abi.encode(u), e, n, dl);
        reg.syncSignerWeightsWithSig(t, u, e, n, dl, sig);
        e = _epoch(t);
        n = bytes32(uint256(9002));
        sig = _adminSig(treasuryPk, t, R.AdminAction.SetRouteCommitment, abi.encode(ROUTE, true), e, n, dl);
        reg.setRouteCommitmentWithSig(t, ROUTE, true, e, n, dl, sig);
        _ok(0, t, bytes32(uint256(9003)));
    }

    // ------------------------------------------------------------ (3) smart-account treasury success

    function test_SmartAccountTreasuryAllSixRelayedActionsSucceed() public {
        address t = acctAddr;
        // 1. syncSignerWeightsWithSig
        R.SignerWeightUpdate[] memory u = _updates(2, 1);
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        bytes memory sig = _adminSig(treasuryPk, t, R.AdminAction.SyncSignerWeights, abi.encode(u), 0, n, dl);
        vm.expectEmit(true, false, false, true, address(reg));
        emit R.PolicyEpochBumped(t, 1);
        vm.prank(relayer);
        reg.syncSignerWeightsWithSig(t, u, 0, n, dl, sig);
        assertEq(_policy(t).activeSignerCount, 2);
        assertEq(reg.signerWeights(t, signers[1]), 1);
        assertTrue(reg.usedAdminNonces(t, n));

        // 2. setRouteCommitmentWithSig
        n = bytes32(uint256(2));
        sig = _adminSig(treasuryPk, t, R.AdminAction.SetRouteCommitment, abi.encode(ROUTE, true), 1, n, dl);
        vm.prank(relayer);
        reg.setRouteCommitmentWithSig(t, ROUTE, true, 1, n, dl, sig);
        assertTrue(reg.allowedRouteCommitments(t, ROUTE));

        // 3. configurePolicyWithSig (stays disabled)
        _ok(0, t, bytes32(uint256(3)));
        assertEq(_policy(t).dualApprovalThresholdUsdCents, THRESHOLD);
        assertFalse(_policy(t).enabled);

        // 4. setEnabledWithSig(true)
        _ok(1, t, bytes32(uint256(4)));
        assertTrue(_policy(t).enabled);

        // 5. bumpPolicyEpochWithSig
        uint256 e = _epoch(t);
        _ok(5, t, bytes32(uint256(5)));
        assertEq(_epoch(t), e + 1);
        assertTrue(_policy(t).enabled);

        // 6. pauseTransfersWithSig
        _ok(4, t, bytes32(uint256(6)));
        assertFalse(_policy(t).enabled);
        assertEq(_epoch(t), e + 2);
        for (uint256 i = 1; i <= 6; ++i) {
            assertTrue(reg.usedAdminNonces(t, bytes32(i)));
        }
    }

    function test_EoaTreasuryAllSixRelayedActionsSucceed() public {
        _prepare(treasury);
        for (uint8 a; a < 6; ++a) {
            uint256 e = _epoch(treasury);
            _ok(a, treasury, bytes32(uint256(100 + a)));
            assertEq(_epoch(treasury), e + 1);
        }
    }

    function test_SmartAccountTransferFlowAfterRelayedSetup() public {
        address t = acctAddr;
        _prepare(t);
        _ok(1, t, bytes32(uint256(50))); // enable
        R.TransferIntent memory i = _intent(5, false, bytes32(uint256(77)));
        i.treasuryAccount = t;
        i.policyEpoch = _epoch(t);
        R.SignerApproval[] memory ap = _approvals(i, 1);
        (, uint32 w, uint8 n, bool solo) = _consume(i, ap);
        assertEq(w, 1);
        assertEq(n, 1);
        assertFalse(solo);
    }

    function test_SmartAccountSignedByWrongOwnerRevertsInvalidSignature() public {
        (, uint256 apk) = makeAddrAndKey("notTheOwner");
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        bytes memory sig = _adminSig(apk, acctAddr, R.AdminAction.PauseTransfers, abi.encode(), 0, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.pauseTransfersWithSig(acctAddr, 0, n, dl, sig);
    }

    // ------------------------------------------------------------ (3) tamper / epoch / deadline / nonce

    function test_TamperedParamsRevertInvalidSignature() public {
        _prepare(acctAddr);
        for (uint8 a; a < 4; ++a) {
            uint256 e = _epoch(acctAddr);
            vm.expectRevert(R.InvalidSignature.selector);
            this.relayExt(a, false, true, acctAddr, e, bytes32(uint256(200 + a)), _dl());
        }
    }

    function test_CrossActionSignatureReplayRevertsInvalidSignature() public {
        _prepare(acctAddr);
        uint256 e = _epoch(acctAddr);
        bytes32 n = bytes32(uint256(300));
        uint64 dl = _dl();
        // signed BumpPolicyEpoch, submitted as PauseTransfers (identical empty params)
        bytes memory sig = _adminSig(treasuryPk, acctAddr, R.AdminAction.BumpPolicyEpoch, abi.encode(), e, n, dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.pauseTransfersWithSig(acctAddr, e, n, dl, sig);
    }

    function test_TamperedNonceOrDeadlineRevertInvalidSignature() public {
        _prepare(acctAddr);
        uint256 e = _epoch(acctAddr);
        uint64 dl = _dl();
        bytes memory sig = _adminSig(treasuryPk, acctAddr, R.AdminAction.BumpPolicyEpoch, abi.encode(), e, bytes32(uint256(1)), dl);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.bumpPolicyEpochWithSig(acctAddr, e, bytes32(uint256(2)), dl, sig);
        vm.expectRevert(R.InvalidSignature.selector);
        reg.bumpPolicyEpochWithSig(acctAddr, e, bytes32(uint256(1)), dl + 1, sig);
    }

    function test_WrongOrStaleEpochRevertsInvalidEpoch() public {
        _prepare(acctAddr);
        for (uint8 a; a < 6; ++a) {
            uint256 e = _epoch(acctAddr);
            vm.expectRevert(R.InvalidEpoch.selector);
            this.relayExt(a, false, false, acctAddr, e + 1, bytes32(uint256(400 + a)), _dl());
            _ok(a, acctAddr, bytes32(uint256(500 + a))); // bumps the epoch
            vm.expectRevert(R.InvalidEpoch.selector); // now `e` is stale
            this.relayExt(a, false, false, acctAddr, e, bytes32(uint256(600 + a)), _dl());
        }
    }

    function test_ExpiredDeadlineRevertsAndBoundaryAccepted() public {
        _prepare(acctAddr);
        for (uint8 a; a < 6; ++a) {
            uint256 e = _epoch(acctAddr);
            vm.expectRevert(R.IntentExpired.selector);
            this.relayExt(a, false, false, acctAddr, e, bytes32(uint256(700 + a)), uint64(block.timestamp - 1));
            // deadline == block.timestamp is still valid
            _relay(a, false, false, acctAddr, e, bytes32(uint256(800 + a)), uint64(block.timestamp));
            assertEq(_epoch(acctAddr), e + 1);
        }
        // time-based expiry of a previously valid signature
        uint256 e2 = _epoch(acctAddr);
        uint64 dl = _dl();
        bytes32 n = bytes32(uint256(900));
        bytes memory sig = _adminSig(treasuryPk, acctAddr, R.AdminAction.BumpPolicyEpoch, abi.encode(), e2, n, dl);
        skip(601);
        vm.expectRevert(R.IntentExpired.selector);
        reg.bumpPolicyEpochWithSig(acctAddr, e2, n, dl, sig);
    }

    function test_ReplayedAdminNonceRevertsInvalidAdminNonce() public {
        _prepare(acctAddr);
        for (uint8 a; a < 6; ++a) {
            bytes32 n = bytes32(uint256(1000 + a));
            _ok(a, acctAddr, n);
            assertTrue(reg.usedAdminNonces(acctAddr, n));
            // fresh signature at the new (valid) epoch, same nonce
            uint256 e = _epoch(acctAddr);
            vm.expectRevert(R.InvalidAdminNonce.selector);
            this.relayExt(a, false, false, acctAddr, e, n, _dl());
        }
    }

    function test_ReplayOfExactSameRelayRevertsStaleEpoch() public {
        uint64 dl = _dl();
        bytes32 n = bytes32(uint256(5));
        bytes memory sig = _adminSig(treasuryPk, acctAddr, R.AdminAction.BumpPolicyEpoch, abi.encode(), 0, n, dl);
        reg.bumpPolicyEpochWithSig(acctAddr, 0, n, dl, sig);
        vm.expectRevert(R.InvalidEpoch.selector);
        reg.bumpPolicyEpochWithSig(acctAddr, 0, n, dl, sig);
    }

    function test_NonceIsPerTreasury() public {
        bytes32 n = bytes32(uint256(5));
        _ok(5, acctAddr, n);
        _ok(5, treasury, n); // same nonce, different treasury: fine
        assertTrue(reg.usedAdminNonces(acctAddr, n));
        assertTrue(reg.usedAdminNonces(treasury, n));
    }

    /// @dev External trampoline so `vm.expectRevert` targets the registry call (not an internal jump).
    function relayExt(uint8 a, bool sb, bool cb, address t, uint256 e, bytes32 n, uint64 dl) external {
        _relay(a, sb, cb, t, e, n, dl);
    }

    // ------------------------------------------------------------ (4) return-bomb / gas burners as treasury

    function _bombTreasury(MockERC1271Signer.Mode m) internal returns (uint256 used) {
        MockERC1271Signer bomb = new MockERC1271Signer(treasury);
        bomb.setMode(m);
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        bytes memory sig = _adminSig(treasuryPk, address(bomb), R.AdminAction.SetEnabled, abi.encode(false), 0, n, dl);
        uint256 g = gasleft();
        vm.expectRevert(R.InvalidSignature.selector);
        reg.setEnabledWithSig{gas: 3_000_000}(address(bomb), false, 0, n, dl, sig);
        used = g - gasleft();
        assertFalse(reg.usedAdminNonces(address(bomb), n), "nonce must roll back");
        assertEq(_epoch(address(bomb)), 0);
    }

    function test_ReturnBombTreasuryFailsCleanlyWithBoundedGas() public {
        assertLt(_bombTreasury(MockERC1271Signer.Mode.ReturnBomb), 650_000);
    }

    function test_RevertBombTreasuryFailsCleanlyWithBoundedGas() public {
        assertLt(_bombTreasury(MockERC1271Signer.Mode.RevertBomb), 650_000);
    }

    function test_GasBurningTreasuryIsCappedAt500kGas() public {
        uint256 used = _bombTreasury(MockERC1271Signer.Mode.BurnGas);
        assertGe(used, 500_000, "callee burned its whole cap");
        assertLt(used, 650_000, "but the registry kept the remaining gas");
    }

    function test_MalformedErc1271TreasuryResponsesAllRejected() public {
        _bombTreasury(MockERC1271Signer.Mode.WrongMagic);
        _bombTreasury(MockERC1271Signer.Mode.LongReturn);
        _bombTreasury(MockERC1271Signer.Mode.ShortReturn);
        _bombTreasury(MockERC1271Signer.Mode.DirtyPadding);
        _bombTreasury(MockERC1271Signer.Mode.Revert);
    }

    // ------------------------------------------------------------ nonReentrant on admin relay (reentrant 1271 treasury)

    function test_ReentrantErc1271TreasuryCannotReenterAdminPath() public {
        MockReentrantSigner r = new MockReentrantSigner();
        // inside the staticcall the "treasury" tries to call bumpPolicyEpoch() on the registry as itself
        r.configure(address(reg), abi.encodeCall(reg.bumpPolicyEpoch, ()));
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        // reentrant signer returns magic only if its re-entrant call FAILED; signature bytes are irrelevant
        reg.setEnabledWithSig(address(r), false, 0, n, dl, hex"00");
        assertEq(_epoch(address(r)), 1, "exactly the relayed mutation, no re-entrant bump");
        assertTrue(reg.usedAdminNonces(address(r), n));
    }
}
