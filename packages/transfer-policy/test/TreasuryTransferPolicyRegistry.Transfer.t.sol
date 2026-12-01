// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";

/// @dev Quorum logic, solo exception, nonUSD rule, zero-threshold rule and intent validity checks.
contract TreasuryTransferPolicyRegistryTransferTest is RegistryTestBase {
    function _revertConsume(bytes4 sel, R.TransferIntent memory i, R.SignerApproval[] memory a) internal {
        vm.expectRevert(sel);
        reg.consumeTransferAuthorization(i, a);
    }

    function _revertVerify(bytes4 sel, R.TransferIntent memory i, R.SignerApproval[] memory a) internal {
        vm.expectRevert(sel);
        reg.verifyTransferAuthorization(i, a);
    }

    function _expectAuthorized(R.TransferIntent memory i, uint32 w, uint8 n, bool solo) internal {
        vm.expectEmit(true, true, true, true, address(reg));
        emit R.TransferAuthorized(
            i.treasuryAccount, _transferDigest(i), i.routeCommitment, i.payloadCommitment, i.policyEpoch, w, n, solo,
            uint64(block.timestamp)
        );
    }

    function _cfgWith(bool solo, bool nonUsd, uint256 thr) internal pure returns (R.PolicyConfigInput memory c) {
        c = _cfg();
        c.allowSoloSingleSigner = solo;
        c.nonUsdRequiresDualApproval = nonUsd;
        c.dualApprovalThresholdUsdCents = thr;
    }

    /// @dev Two registered signers with distinct weights.
    function _setupWeights(uint32 w0, uint32 w1, R.PolicyConfigInput memory c) internal {
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(signers[0], w0);
        u[1] = R.SignerWeightUpdate(signers[1], w1);
        vm.startPrank(treasury);
        reg.syncSignerWeights(u);
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(c);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ (5) below threshold

    function test_BelowThresholdPassesWithOneValidSignerAndEmitsEvent() public {
        _setup(2);
        R.TransferIntent memory i = _intent(THRESHOLD - 1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        _expectAuthorized(i, 1, 1, false);
        (bytes32 h, uint32 w, uint8 n, bool solo) = _consume(i, a);
        assertEq(h, _transferDigest(i));
        assertEq(w, 1);
        assertEq(n, 1);
        assertFalse(solo);
        assertTrue(reg.consumedIntents(h));
    }

    function test_ZeroApprovalsRevertQuorumNotMet() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        _revertConsume(R.QuorumNotMet.selector, i, new R.SignerApproval[](0));
        _revertVerify(R.QuorumNotMet.selector, i, new R.SignerApproval[](0));
    }

    function test_InvalidSignatureReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        bytes32 d = _transferDigest(i);
        R.SignerApproval[] memory a = new R.SignerApproval[](1);
        // registered signer[0], but signed by signer[1]'s key
        a[0] = R.SignerApproval(signers[0], _sign(pks[1], d));
        _revertConsume(R.InvalidSignature.selector, i, a);
        // signature over a different digest
        a[0] = R.SignerApproval(signers[0], _sign(pks[0], keccak256("other")));
        _revertConsume(R.InvalidSignature.selector, i, a);
        // all-zero 65 byte signature
        a[0] = R.SignerApproval(signers[0], new bytes(65));
        _revertConsume(R.InvalidSignature.selector, i, a);
        // empty signature
        a[0] = R.SignerApproval(signers[0], "");
        _revertConsume(R.InvalidSignature.selector, i, a);
    }

    function test_UnregisteredSignerRevertsUnknownSigner() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = new R.SignerApproval[](1);
        a[0] = R.SignerApproval(signers[5], _sign(pks[5], _transferDigest(i)));
        _revertConsume(R.UnknownSigner.selector, i, a);
    }

    function test_EverySuppliedApprovalIsVerifiedNotJustASufficientPrefix() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1); // below threshold: signer 0 alone would suffice
        R.SignerApproval[] memory a = _approvals(i, 2);
        a[1].signature = _sign(pks[0], _transferDigest(i)); // wrong key for signer 1
        _revertConsume(R.InvalidSignature.selector, i, a);
    }

    function test_VerifyIsReadOnlyAndDoesNotConsume() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        (bytes32 h, uint32 w, uint8 n, bool solo) = reg.verifyTransferAuthorization(i, a);
        assertEq(h, _transferDigest(i));
        assertEq(w, 1);
        assertEq(n, 1);
        assertFalse(solo);
        assertFalse(reg.consumedIntents(h));
        reg.verifyTransferAuthorization(i, a); // still verifiable
    }

    function test_ConsumeIsPermissionless() public {
        _setup(2);
        R.TransferIntent memory i1 = _intent(1, false, bytes32(uint256(1)));
        R.TransferIntent memory i2 = _intent(1, false, bytes32(uint256(2)));
        R.SignerApproval[] memory a1 = _approvals(i1, 1);
        R.SignerApproval[] memory a2 = _approvals(i2, 1);
        vm.prank(attacker);
        reg.consumeTransferAuthorization(i1, a1);
        vm.prank(address(0xdead));
        reg.consumeTransferAuthorization(i2, a2);
        vm.prank(treasury);
        vm.expectRevert(R.IntentAlreadyConsumed.selector);
        reg.consumeTransferAuthorization(i2, a2);
        assertTrue(reg.consumedIntents(_transferDigest(i1)));
        assertTrue(reg.consumedIntents(_transferDigest(i2)));
    }

    // ------------------------------------------------------------ (6)/(7) dual approval on a 2-signer team

    function test_AtOrAboveThresholdFailsWithOneSignerEvenIfWeightMeetsDualWeight() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinWeight = 5;
        _setupWeights(10, 1, c); // signer 0 alone has weight 10 >= dualMinWeight
        R.TransferIntent memory i = _intent(THRESHOLD); // exactly at threshold
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        i = _intent(THRESHOLD + 1);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        i = _intent(type(uint256).max);
        _revertVerify(R.QuorumNotMet.selector, i, _approvals(i, 1));
        // below the threshold the very same signer is enough
        i = _intent(THRESHOLD - 1);
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
    }

    function test_AtOrAboveThresholdSucceedsWithTwoDistinctSignersMeetingWeight() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinWeight = 5;
        _setupWeights(4, 1, c);
        R.TransferIntent memory i = _intent(THRESHOLD);
        R.SignerApproval[] memory a = _approvals(i, 2);
        _expectAuthorized(i, 5, 2, false);
        (, uint32 w, uint8 n, bool solo) = _consume(i, a);
        assertEq(w, 5);
        assertEq(n, 2);
        assertFalse(solo);
    }

    function test_TwoSignersBelowDualMinWeightFailQuorum() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinWeight = 6;
        _setupWeights(4, 1, c); // total 5 < 6
        R.TransferIntent memory i = _intent(THRESHOLD);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 2));
    }

    function test_SingleWeightBelowSingleMinWeightFailsBelowThreshold() public {
        R.PolicyConfigInput memory c = _cfg();
        c.singleMinWeight = 3;
        c.dualMinWeight = 3;
        _setupWeights(2, 2, c);
        R.TransferIntent memory i = _intent(1);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        reg.verifyTransferAuthorization(i, _approvals(i, 2)); // 4 >= 3
    }

    function test_SingleMinSignersAboveOneIsEnforcedBelowThreshold() public {
        R.PolicyConfigInput memory c = _cfg();
        c.singleMinSigners = 2;
        _setup(3, 1, c);
        R.TransferIntent memory i = _intent(1);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        reg.verifyTransferAuthorization(i, _approvals(i, 2));
    }

    function test_DualMinSignersThreeIsEnforced() public {
        R.PolicyConfigInput memory c = _cfg();
        c.dualMinSigners = 3;
        c.dualMinWeight = 1;
        _setup(3, 1, c);
        R.TransferIntent memory i = _intent(THRESHOLD);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 2));
        reg.verifyTransferAuthorization(i, _approvals(i, 3));
    }

    // ------------------------------------------------------------ (8) solo exception

    function test_SoloExceptionAllowsOneSignatureAboveThreshold() public {
        _setup(1, 1, _cfgWith(true, false, THRESHOLD));
        R.TransferIntent memory i = _intent(THRESHOLD);
        R.SignerApproval[] memory a = _approvals(i, 1);
        bytes32 h = _transferDigest(i);
        assertFalse(reg.consumedIntents(h));
        _expectAuthorized(i, 1, 1, true);
        (bytes32 rh, uint32 w, uint8 n, bool solo) = _consume(i, a);
        assertEq(rh, h);
        assertEq(w, 1);
        assertEq(n, 1);
        assertTrue(solo);
        assertTrue(reg.consumedIntents(h), "consumedIntents burnt");
        _revertConsume(R.IntentAlreadyConsumed.selector, i, a);
    }

    function test_SoloExceptionNotFlaggedBelowThresholdAndNeedsSingleWeight() public {
        _setup(1, 1, _cfgWith(true, false, THRESHOLD));
        R.TransferIntent memory i = _intent(THRESHOLD - 1);
        (,,, bool solo) = reg.verifyTransferAuthorization(i, _approvals(i, 1));
        assertFalse(solo);
    }

    function test_SoloExceptionStillRequiresSingleMinWeight() public {
        R.PolicyConfigInput memory c = _cfgWith(true, false, THRESHOLD);
        c.singleMinWeight = 5;
        c.dualMinWeight = 5;
        _setup(1, 4, c);
        R.TransferIntent memory i = _intent(THRESHOLD);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
    }

    function test_SoloTeamWithoutOptInStillNeedsDualApproval() public {
        _setup(1, 1, _cfgWith(false, false, THRESHOLD));
        R.TransferIntent memory i = _intent(THRESHOLD);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1)); // dual unattainable by one signer
    }

    // ------------------------------------------------------------ (9) auto-revocation

    function test_AddingSecondSignerAutoRevokesSoloException() public {
        _setup(1, 1, _cfgWith(true, false, THRESHOLD));
        R.TransferIntent memory i = _intent(THRESHOLD, false, bytes32(uint256(1)));
        (,,, bool solo) = reg.verifyTransferAuthorization(i, _approvals(i, 1));
        assertTrue(solo);

        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[1], 1));
        assertEq(_policy(treasury).activeSignerCount, 2);
        assertTrue(_policy(treasury).allowSoloSingleSigner, "flag remains set");
        // the pre-existing signature is dead (epoch moved)...
        _revertConsume(R.InvalidEpoch.selector, i, _approvals(i, 1));
        // ...and a freshly signed single-signer approval no longer qualifies
        R.TransferIntent memory j = _intent(THRESHOLD, false, bytes32(uint256(2)));
        _revertConsume(R.QuorumNotMet.selector, j, _approvals(j, 1));
        (,,, solo) = reg.verifyTransferAuthorization(j, _approvals(j, 2));
        assertFalse(solo);

        // removing the second signer restores the exception (activeSignerCount == 1)
        vm.prank(treasury);
        reg.syncSignerWeights(_one(signers[1], 0));
        R.TransferIntent memory k = _intent(THRESHOLD, false, bytes32(uint256(3)));
        (,,, solo) = reg.verifyTransferAuthorization(k, _approvals(k, 1));
        assertTrue(solo);
    }

    // ------------------------------------------------------------ (10) approvals ordering

    function test_UnsortedApprovalsRevert() public {
        _setup(2);
        R.TransferIntent memory i = _intent(THRESHOLD);
        R.SignerApproval[] memory a = _approvals(i, 2);
        R.SignerApproval memory tmp = a[0];
        a[0] = a[1];
        a[1] = tmp;
        _revertConsume(R.DuplicateOrUnsortedSigners.selector, i, a);
        _revertVerify(R.DuplicateOrUnsortedSigners.selector, i, a);
    }

    function test_DuplicateApprovalsRevert() public {
        _setup(2);
        R.TransferIntent memory i = _intent(THRESHOLD);
        R.SignerApproval[] memory a = _approvals(i, 2);
        a[1] = a[0]; // same signer twice must not double-count weight
        _revertConsume(R.DuplicateOrUnsortedSigners.selector, i, a);
    }

    function test_ZeroAddressApprovalRevertsAsUnsorted() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = new R.SignerApproval[](1);
        a[0] = R.SignerApproval(address(0), new bytes(65));
        _revertConsume(R.DuplicateOrUnsortedSigners.selector, i, a);
    }

    function test_MoreThan255ApprovalsRevertTooManySigners() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = new R.SignerApproval[](256);
        _revertConsume(R.TooManySigners.selector, i, a);
    }

    function test_SyncSignerWeightsRelayedDuplicateAndUnsortedRevert() public {
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](2);
        u[0] = R.SignerWeightUpdate(signers[1], 1);
        u[1] = R.SignerWeightUpdate(signers[0], 1);
        uint64 dl = _dl();
        bytes32 n = bytes32(uint256(1));
        bytes memory sig = _adminSig(treasuryPk, treasury, R.AdminAction.SyncSignerWeights, abi.encode(u), 0, n, dl);
        vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        reg.syncSignerWeightsWithSig(treasury, u, 0, n, dl, sig);
        u[1] = u[0];
        sig = _adminSig(treasuryPk, treasury, R.AdminAction.SyncSignerWeights, abi.encode(u), 0, n, dl);
        vm.expectRevert(R.DuplicateOrUnsortedSigners.selector);
        reg.syncSignerWeightsWithSig(treasury, u, 0, n, dl, sig);
        assertFalse(reg.usedAdminNonces(treasury, n), "failed relay rolls back nonce");
    }

    // ------------------------------------------------------------ (11) nonUsdRequiresDualApproval

    function test_NonUsdRequiresDualApprovalOnTwoSignerTeam() public {
        _setup(2, 1, _cfgWith(false, true, THRESHOLD));
        R.TransferIntent memory i = _intent(1, true, bytes32(uint256(1)));
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        (,, uint8 n, bool solo) = reg.verifyTransferAuthorization(i, _approvals(i, 2));
        assertEq(n, 2);
        assertFalse(solo);
        // USD transfer of the same amount keeps single approval
        R.TransferIntent memory u = _intent(1, false, bytes32(uint256(2)));
        reg.verifyTransferAuthorization(u, _approvals(u, 1));
    }

    function test_NonUsdFlagIgnoredWhenRuleDisabled() public {
        _setup(2, 1, _cfgWith(false, false, THRESHOLD));
        R.TransferIntent memory i = _intent(1, true, bytes32(uint256(1)));
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
    }

    function test_NonUsdHonorsSoloException() public {
        _setup(1, 1, _cfgWith(true, true, THRESHOLD));
        R.TransferIntent memory i = _intent(1, true, bytes32(uint256(1)));
        _expectAuthorized(i, 1, 1, true);
        (,,, bool solo) = _consume(i, _approvals(i, 1));
        assertTrue(solo);
    }

    function test_NonUsdSoloTeamWithoutOptInCannotMeetDual() public {
        _setup(1, 1, _cfgWith(false, true, THRESHOLD));
        R.TransferIntent memory i = _intent(1, true, bytes32(uint256(1)));
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
    }

    // ------------------------------------------------------------ (12) zero threshold

    function test_ZeroThresholdWithZeroAmountEnforcesDualApproval() public {
        _setup(2, 1, _cfgWith(false, false, 0));
        R.TransferIntent memory i = _intent(0);
        _revertConsume(R.QuorumNotMet.selector, i, _approvals(i, 1));
        (,, uint8 n, bool solo) = _consume(i, _approvals(i, 2));
        assertEq(n, 2);
        assertFalse(solo);
    }

    function test_ZeroThresholdWithZeroAmountHonorsSoloException() public {
        _setup(1, 1, _cfgWith(true, false, 0));
        R.TransferIntent memory i = _intent(0);
        _expectAuthorized(i, 1, 1, true);
        (,,, bool solo) = _consume(i, _approvals(i, 1));
        assertTrue(solo);
    }

    // ------------------------------------------------------------ (13) intent validity

    function test_ReplayOfConsumedIntentReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        _consume(i, a);
        _revertConsume(R.IntentAlreadyConsumed.selector, i, a);
        _revertVerify(R.IntentAlreadyConsumed.selector, i, a);
        // a different nonce is a different intent
        R.TransferIntent memory j = _intent(1, false, bytes32(uint256(2)));
        assertTrue(_transferDigest(j) != _transferDigest(i));
        _consume(j, _approvals(j, 1));
    }

    function test_ExpiredDeadlineReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        i.deadline = uint64(block.timestamp - 1);
        _revertConsume(R.IntentExpired.selector, i, _approvals(i, 1));
        // deadline == now is valid
        i.deadline = uint64(block.timestamp);
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
    }

    function test_SignatureExpiresWithTime() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        skip(601);
        _revertConsume(R.IntentExpired.selector, i, a);
    }

    function test_TtlLongerThanMaxIntentTtlReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        i.deadline = uint64(block.timestamp + TTL + 1);
        _revertConsume(R.IntentTtlExceeded.selector, i, _approvals(i, 1));
        i.deadline = uint64(block.timestamp + TTL); // boundary ok
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
        i.deadline = type(uint64).max; // no overflow, clean revert
        _revertConsume(R.IntentTtlExceeded.selector, i, _approvals(i, 1));
    }

    function test_RevokedRouteRevertsAndOldIntentIsStale() public {
        _setup(2);
        R.TransferIntent memory old = _intent(1);
        vm.prank(treasury);
        reg.setRouteCommitment(ROUTE, false);
        _revertConsume(R.InvalidEpoch.selector, old, _approvals(old, 1));
        R.TransferIntent memory fresh = _intent(1);
        _revertConsume(R.RouteNotAllowed.selector, fresh, _approvals(fresh, 1));
    }

    function test_NeverAllowedRouteReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        i.routeCommitment = keccak256("unlisted");
        _revertConsume(R.RouteNotAllowed.selector, i, _approvals(i, 1));
    }

    function test_StalePolicyEpochReverts() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        vm.prank(treasury);
        reg.bumpPolicyEpoch();
        _revertConsume(R.InvalidEpoch.selector, i, a);
        R.TransferIntent memory future = _intent(1);
        future.policyEpoch += 1;
        _revertConsume(R.InvalidEpoch.selector, future, _approvals(future, 1));
        R.TransferIntent memory fresh = _intent(1);
        _consume(fresh, _approvals(fresh, 1));
    }

    function test_IntentFieldTamperingInvalidatesSignatures() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        i.payloadCommitment = keccak256("different payload");
        _revertConsume(R.InvalidSignature.selector, i, a);
        i = _intent(1);
        i.amountUsdCents = 2;
        _revertConsume(R.InvalidSignature.selector, i, a);
        i = _intent(1);
        i.isNonUsd = true;
        _revertConsume(R.InvalidSignature.selector, i, a);
    }

    function test_ApprovalsAreBoundToTreasury() public {
        _setup(2);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _approvals(i, 1);
        // another team sharing the same signer + route cannot reuse the signature
        vm.startPrank(attacker);
        reg.syncSignerWeights(_one(signers[0], 1));
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();
        i.treasuryAccount = attacker;
        i.policyEpoch = _epoch(attacker);
        _revertConsume(R.InvalidSignature.selector, i, a);
    }
}
