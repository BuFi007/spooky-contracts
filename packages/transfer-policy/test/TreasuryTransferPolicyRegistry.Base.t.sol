// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TreasuryTransferPolicyRegistry as R} from "../src/bufi/transfer-policy/TreasuryTransferPolicyRegistry.sol";

/// @dev Shared fixtures. Contains NO test functions: every category file inherits it.
abstract contract RegistryTestBase is Test {
    R internal reg;
    address internal treasury;
    uint256 internal treasuryPk;
    address internal attacker = makeAddr("attacker");
    address internal relayer = makeAddr("relayer");

    // 8 EOA signers sorted by ascending address (signers[i] has key pks[i]).
    address[] internal signers;
    uint256[] internal pks;

    bytes32 internal constant ROUTE = keccak256("route");
    bytes32 internal constant PAYLOAD = keccak256("payload");
    uint256 internal constant THRESHOLD = 1_000_000;
    uint64 internal constant TTL = 3600;

    bytes32 internal constant TRANSFER_TYPEHASH = keccak256(
        "TransferIntent(address treasuryAccount,bytes32 routeCommitment,bytes32 payloadCommitment,uint256 amountUsdCents,bool isNonUsd,uint256 policyEpoch,bytes32 intentNonce,uint64 deadline)"
    );
    bytes32 internal constant ADMIN_TYPEHASH = keccak256(
        "PolicyAdminAuthorization(address treasuryAccount,uint8 action,bytes32 paramsHash,uint256 policyEpoch,bytes32 nonce,uint64 deadline)"
    );

    function setUp() public virtual {
        vm.warp(1_700_000_000);
        reg = new R();
        (treasury, treasuryPk) = makeAddrAndKey("treasury");
        for (uint256 i; i < 8; ++i) {
            (address a, uint256 k) = makeAddrAndKey(string.concat("signer", vm.toString(i)));
            signers.push(a);
            pks.push(k);
        }
        for (uint256 i; i < 8; ++i) {
            for (uint256 j; j + 1 < 8 - i; ++j) {
                if (signers[j] > signers[j + 1]) {
                    (signers[j], signers[j + 1]) = (signers[j + 1], signers[j]);
                    (pks[j], pks[j + 1]) = (pks[j + 1], pks[j]);
                }
            }
        }
    }

    // ---------------------------------------------------------------- policy helpers

    function _policy(address t) internal view returns (R.TransferPolicy memory p) {
        // The public getter returns 11 static values == ABI encoding of the static struct.
        (bool ok, bytes memory data) = address(reg).staticcall(abi.encodeCall(reg.policies, (t)));
        require(ok, "policies getter failed");
        p = abi.decode(data, (R.TransferPolicy));
    }

    function _epoch(address t) internal view returns (uint256) {
        return _policy(t).policyEpoch;
    }

    function _cfg() internal pure returns (R.PolicyConfigInput memory c) {
        c.enabled = true;
        c.singleMinSigners = 1;
        c.dualMinSigners = 2;
        c.singleMinWeight = 1;
        c.dualMinWeight = 2;
        c.maxIntentTtlSeconds = TTL;
        c.dualApprovalThresholdUsdCents = THRESHOLD;
    }

    function _updates(uint256 n, uint32 w) internal view returns (R.SignerWeightUpdate[] memory u) {
        u = new R.SignerWeightUpdate[](n);
        for (uint256 i; i < n; ++i) {
            u[i] = R.SignerWeightUpdate(signers[i], w);
        }
    }

    function _one(address s, uint32 w) internal pure returns (R.SignerWeightUpdate[] memory u) {
        u = new R.SignerWeightUpdate[](1);
        u[0] = R.SignerWeightUpdate(s, w);
    }

    /// @dev Treasury (an EOA acting directly) registers n signers of weight w, the default route, and config c.
    function _setup(uint256 n, uint32 w, R.PolicyConfigInput memory c) internal {
        vm.startPrank(treasury);
        reg.syncSignerWeights(_updates(n, w));
        reg.setRouteCommitment(ROUTE, true);
        reg.configurePolicy(c);
        vm.stopPrank();
    }

    function _setup(uint256 n) internal {
        _setup(n, 1, _cfg());
    }

    // ---------------------------------------------------------------- EIP-712 (independent of the contract)

    function _domainSeparator() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes("TreasuryTransferPolicyRegistry")),
                keccak256(bytes("1")),
                block.chainid,
                address(reg)
            )
        );
    }

    function _transferDigest(R.TransferIntent memory i) internal view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                TRANSFER_TYPEHASH,
                i.treasuryAccount,
                i.routeCommitment,
                i.payloadCommitment,
                i.amountUsdCents,
                i.isNonUsd,
                i.policyEpoch,
                i.intentNonce,
                i.deadline
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
    }

    function _adminDigest(
        address t,
        R.AdminAction a,
        bytes memory params,
        uint256 epoch,
        bytes32 nonce,
        uint64 deadline
    ) internal view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(ADMIN_TYPEHASH, t, uint8(a), keccak256(params), epoch, nonce, deadline));
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparator(), structHash));
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev Treasury-EOA (or owner-key) signature over an admin authorization.
    function _adminSig(
        uint256 pk,
        address t,
        R.AdminAction a,
        bytes memory params,
        uint256 epoch,
        bytes32 nonce,
        uint64 deadline
    ) internal view returns (bytes memory) {
        return _sign(pk, _adminDigest(t, a, params, epoch, nonce, deadline));
    }

    function _dl() internal view returns (uint64) {
        return uint64(block.timestamp + 600);
    }

    // ---------------------------------------------------------------- transfer helpers

    function _intent(uint256 amount, bool nonUsd, bytes32 nonce) internal view returns (R.TransferIntent memory i) {
        i.treasuryAccount = treasury;
        i.routeCommitment = ROUTE;
        i.payloadCommitment = PAYLOAD;
        i.amountUsdCents = amount;
        i.isNonUsd = nonUsd;
        i.policyEpoch = _epoch(treasury);
        i.intentNonce = nonce;
        i.deadline = _dl();
    }

    function _intent(uint256 amount) internal view returns (R.TransferIntent memory) {
        return _intent(amount, false, bytes32(uint256(1)));
    }

    /// @dev Valid EOA approvals from signers[0..count) over the intent digest.
    function _approvals(R.TransferIntent memory i, uint256 count) internal view returns (R.SignerApproval[] memory a) {
        bytes32 d = _transferDigest(i);
        a = new R.SignerApproval[](count);
        for (uint256 k; k < count; ++k) {
            a[k] = R.SignerApproval(signers[k], _sign(pks[k], d));
        }
    }

    function _consume(R.TransferIntent memory i, R.SignerApproval[] memory a)
        internal
        returns (bytes32 h, uint32 w, uint8 n, bool solo)
    {
        vm.prank(relayer);
        return reg.consumeTransferAuthorization(i, a);
    }
}
