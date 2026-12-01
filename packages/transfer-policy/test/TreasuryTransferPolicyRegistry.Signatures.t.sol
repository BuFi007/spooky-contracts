// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";
import {RegistryTestBase} from "./TreasuryTransferPolicyRegistry.Base.t.sol";
import {MockERC1271Signer, MockReentrantSigner} from "./helpers/RegistryMocks.sol";

/// @dev ECDSA strictness, ERC-1271 signers, return-bomb signers, weight overflow and re-entrancy.
contract TreasuryTransferPolicyRegistrySignaturesTest is RegistryTestBase {
    uint256 internal constant SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    function _revertConsume(bytes4 sel, R.TransferIntent memory i, R.SignerApproval[] memory a) internal {
        vm.expectRevert(sel);
        reg.consumeTransferAuthorization(i, a);
    }

    function _one1(address s, bytes memory sig) internal pure returns (R.SignerApproval[] memory a) {
        a = new R.SignerApproval[](1);
        a[0] = R.SignerApproval(s, sig);
    }

    /// @dev Registers `s` (single signer, weight 1) + route + default config.
    function _setupSigner(address s) internal {
        vm.startPrank(treasury);
        reg.syncSignerWeights(_one(s, 1));
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();
    }

    function _setupWeights(uint32[] memory ws) internal {
        R.SignerWeightUpdate[] memory u = new R.SignerWeightUpdate[](ws.length);
        for (uint256 k; k < ws.length; ++k) {
            u[k] = R.SignerWeightUpdate(signers[k], ws[k]);
        }
        vm.startPrank(treasury);
        reg.syncSignerWeights(u);
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();
    }

    // ------------------------------------------------------------ strict ECDSA (EOA signers)

    function test_ValidEoaSignaturePasses() public {
        _setup(1);
        R.TransferIntent memory i = _intent(1);
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
    }

    function test_MalleableHighSSignatureRejected() public {
        _setup(1);
        R.TransferIntent memory i = _intent(1);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[0], _transferDigest(i));
        assertLt(uint256(s), SECP_N / 2 + 1, "foundry returns low-s");
        bytes memory malleated = abi.encodePacked(r, bytes32(SECP_N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        // sanity: ecrecover accepts the malleated twin and returns the same signer
        assertEq(ecrecover(_transferDigest(i), v == 27 ? 28 : 27, r, bytes32(SECP_N - uint256(s))), signers[0]);
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], malleated));
        // original still fine
        reg.verifyTransferAuthorization(i, _approvals(i, 1));
    }

    function test_WrongLengthSignaturesRejected() public {
        _setup(1);
        R.TransferIntent memory i = _intent(1);
        bytes memory good = _sign(pks[0], _transferDigest(i));
        bytes memory short = new bytes(64);
        for (uint256 k; k < 64; ++k) {
            short[k] = good[k];
        }
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], short));
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], abi.encodePacked(good, uint8(0))));
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], new bytes(0)));
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], new bytes(1)));
    }

    function test_InvalidRecoveryIdRejected() public {
        _setup(1);
        R.TransferIntent memory i = _intent(1);
        (, bytes32 r, bytes32 s) = vm.sign(pks[0], _transferDigest(i));
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], abi.encodePacked(r, s, uint8(29))));
        _revertConsume(R.InvalidSignature.selector, i, _one1(signers[0], abi.encodePacked(r, s, uint8(0))));
    }

    function test_MalleableAdminSignatureRejected() public {
        bytes32 n = bytes32(uint256(1));
        uint64 dl = _dl();
        bytes32 d = _adminDigest(treasury, R.AdminAction.BumpPolicyEpoch, abi.encode(), 0, n, dl);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(treasuryPk, d);
        bytes memory bad = abi.encodePacked(r, bytes32(SECP_N - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(R.InvalidSignature.selector);
        reg.bumpPolicyEpochWithSig(treasury, 0, n, dl, bad);
        reg.bumpPolicyEpochWithSig(treasury, 0, n, dl, abi.encodePacked(r, s, v)); // canonical form works
        assertEq(_epoch(treasury), 1);
    }

    // ------------------------------------------------------------ ERC-1271 signers

    function test_Erc1271SignerApprovalSucceeds() public {
        MockERC1271Signer acct = new MockERC1271Signer(signers[0]);
        _setupSigner(address(acct));
        R.TransferIntent memory i = _intent(1);
        bytes memory sig = _sign(pks[0], _transferDigest(i));
        _consume(i, _one1(address(acct), sig));
        assertTrue(reg.consumedIntents(_transferDigest(i)));
    }

    function test_Erc1271SignerWithWrongOwnerSignatureRejected() public {
        MockERC1271Signer acct = new MockERC1271Signer(signers[0]);
        _setupSigner(address(acct));
        R.TransferIntent memory i = _intent(1);
        _revertConsume(R.InvalidSignature.selector, i, _one1(address(acct), _sign(pks[1], _transferDigest(i))));
    }

    function test_MixedEoaAndSmartAccountDualApprovalSorted() public {
        MockERC1271Signer acct = new MockERC1271Signer(signers[1]);
        address eoa = signers[0];
        vm.startPrank(treasury);
        reg.syncSignerWeights(_one(eoa, 1));
        reg.syncSignerWeights(_one(address(acct), 1));
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();
        R.TransferIntent memory i = _intent(THRESHOLD);
        bytes32 d = _transferDigest(i);
        R.SignerApproval[] memory a = new R.SignerApproval[](2);
        R.SignerApproval memory eoaA = R.SignerApproval(eoa, _sign(pks[0], d));
        R.SignerApproval memory smartA = R.SignerApproval(address(acct), _sign(pks[1], d));
        bool eoaFirst = eoa < address(acct);
        a[0] = eoaFirst ? eoaA : smartA;
        a[1] = eoaFirst ? smartA : eoaA;
        (, uint32 w, uint8 n,) = _consume(i, a);
        assertEq(w, 2);
        assertEq(n, 2);
    }

    function _expectSignerRejected(MockERC1271Signer acct, MockERC1271Signer.Mode m) internal {
        acct.setMode(m);
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _one1(address(acct), _sign(pks[0], _transferDigest(i)));
        _revertConsume(R.InvalidSignature.selector, i, a);
    }

    function test_Erc1271WrongMagicOrMalformedReturnRejected() public {
        MockERC1271Signer acct = new MockERC1271Signer(signers[0]);
        _setupSigner(address(acct));
        _expectSignerRejected(acct, MockERC1271Signer.Mode.WrongMagic);
        _expectSignerRejected(acct, MockERC1271Signer.Mode.LongReturn); // 64 bytes, right magic prefix
        _expectSignerRejected(acct, MockERC1271Signer.Mode.ShortReturn); // 4 bytes
        _expectSignerRejected(acct, MockERC1271Signer.Mode.DirtyPadding); // non-canonical padding
        _expectSignerRejected(acct, MockERC1271Signer.Mode.Revert);
        // and the same signer is accepted again once it behaves
        acct.setMode(MockERC1271Signer.Mode.Valid);
        R.TransferIntent memory i = _intent(1);
        reg.verifyTransferAuthorization(i, _one1(address(acct), _sign(pks[0], _transferDigest(i))));
    }

    function _bombSigner(MockERC1271Signer.Mode m) internal returns (uint256 used) {
        MockERC1271Signer bomb = new MockERC1271Signer(signers[0]);
        bomb.setMode(m);
        _setupSigner(address(bomb));
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _one1(address(bomb), _sign(pks[0], _transferDigest(i)));
        uint256 g = gasleft();
        vm.expectRevert(R.InvalidSignature.selector);
        reg.consumeTransferAuthorization{gas: 3_000_000}(i, a);
        used = g - gasleft();
        assertFalse(reg.consumedIntents(_transferDigest(i)));
    }

    function test_ReturnBombSignerFailsCleanlyWithBoundedGas() public {
        assertLt(_bombSigner(MockERC1271Signer.Mode.ReturnBomb), 700_000);
    }

    function test_RevertBombSignerFailsCleanlyWithBoundedGas() public {
        assertLt(_bombSigner(MockERC1271Signer.Mode.RevertBomb), 700_000);
    }

    function test_GasBurningSignerIsCappedAt500kGas() public {
        uint256 used = _bombSigner(MockERC1271Signer.Mode.BurnGas);
        assertGe(used, 500_000);
        assertLt(used, 700_000);
    }

    function test_BombSignerAlongsideValidSignerStillFailsWholeApproval() public {
        MockERC1271Signer bomb = new MockERC1271Signer(signers[7]);
        bomb.setMode(MockERC1271Signer.Mode.ReturnBomb);
        vm.startPrank(treasury);
        reg.syncSignerWeights(_one(signers[0], 1));
        reg.syncSignerWeights(_one(address(bomb), 1));
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(_cfg());
        vm.stopPrank();
        R.TransferIntent memory i = _intent(1);
        bytes32 d = _transferDigest(i);
        R.SignerApproval[] memory a = new R.SignerApproval[](2);
        R.SignerApproval memory good = R.SignerApproval(signers[0], _sign(pks[0], d));
        R.SignerApproval memory evil = R.SignerApproval(address(bomb), _sign(pks[7], d));
        bool goodFirst = signers[0] < address(bomb);
        a[0] = goodFirst ? good : evil;
        a[1] = goodFirst ? evil : good;
        _revertConsume(R.InvalidSignature.selector, i, a);
    }

    // ------------------------------------------------------------ re-entrancy

    function test_ReentrantErc1271SignerCannotReenterConsume() public {
        MockReentrantSigner rs = new MockReentrantSigner();
        _setupSigner(address(rs));
        R.TransferIntent memory i = _intent(1);
        R.SignerApproval[] memory a = _one1(address(rs), "");
        // the signer tries to consume the very same intent again during verification
        rs.configure(address(reg), abi.encodeCall(reg.consumeTransferAuthorization, (i, a)));
        vm.expectEmit(true, true, true, true, address(reg));
        emit R.TransferAuthorized(
            treasury, _transferDigest(i), ROUTE, PAYLOAD, i.policyEpoch, 1, 1, false, uint64(block.timestamp)
        );
        (, uint32 w, uint8 n,) = _consume(i, a);
        assertEq(w, 1);
        assertEq(n, 1);
        assertTrue(reg.consumedIntents(_transferDigest(i)));
        // it is consumed exactly once
        _revertConsume(R.IntentAlreadyConsumed.selector, i, a);
    }

    function test_ReentrantErc1271SignerCannotMutatePolicyDuringVerification() public {
        MockReentrantSigner rs = new MockReentrantSigner();
        _setupSigner(address(rs));
        rs.configure(address(reg), abi.encodeCall(reg.bumpPolicyEpoch, ()));
        R.TransferIntent memory i = _intent(1);
        _consume(i, _one1(address(rs), ""));
        assertEq(_epoch(address(rs)), 0, "re-entrant admin call must not have run");
        assertEq(_epoch(treasury), i.policyEpoch);
    }

    // ------------------------------------------------------------ WeightOverflow

    function test_WeightOverflowRevertsInsteadOfTruncating() public {
        uint32[] memory ws = new uint32[](2);
        ws[0] = type(uint32).max;
        ws[1] = 1;
        _setupWeights(ws);
        R.TransferIntent memory i = _intent(THRESHOLD);
        _revertConsume(R.WeightOverflow.selector, i, _approvals(i, 2));
        vm.expectRevert(R.WeightOverflow.selector);
        reg.verifyTransferAuthorization(i, _approvals(i, 2));
    }

    function test_WeightOverflowAcrossThreeSigners() public {
        uint32[] memory ws = new uint32[](3);
        ws[0] = type(uint32).max - 1;
        ws[1] = 1;
        ws[2] = 1;
        _setupWeights(ws);
        R.TransferIntent memory i = _intent(THRESHOLD);
        (, uint32 w,,) = reg.verifyTransferAuthorization(i, _approvals(i, 2));
        assertEq(w, type(uint32).max, "exactly uint32.max is allowed");
        _revertConsume(R.WeightOverflow.selector, i, _approvals(i, 3));
    }

    function test_MaxUint32WeightAloneIsAccepted() public {
        uint32[] memory ws = new uint32[](1);
        ws[0] = type(uint32).max;
        _setupWeights(ws);
        R.TransferIntent memory i = _intent(1);
        (, uint32 w,,) = _consume(i, _approvals(i, 1));
        assertEq(w, type(uint32).max);
    }
}
