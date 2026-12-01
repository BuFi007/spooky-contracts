// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @dev Smart-account mock: ERC-1271 validates an owner's 65-byte ECDSA signature.
contract MockSCA {
    address public immutable owner;

    constructor(address owner_) {
        owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        (address r, ECDSA.RecoverError e,) = ECDSA.tryRecover(hash, sig);
        return (e == ECDSA.RecoverError.NoError && r == owner) ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

/// @dev Collection of misbehaving ERC-1271 signers selected at construction.
contract BadSigner {
    enum Kind {
        InfiniteLoop, // burns all forwarded gas
        Reverts, // reverts with reason
        WrongMagic, // returns a different bytes4
        ReturnBomb, // returns 100_000 bytes starting with the correct magic
        Short31, // returns 31 bytes (correct magic prefix)
        Short4, // returns 4 bytes (correct magic)
        Empty, // returns nothing
        NonCanonical, // magic with dirty low bytes
        StateWrite // tries SSTORE (illegal in staticcall) then returns magic
    }

    Kind public immutable kind;
    uint256 public counter;

    constructor(Kind kind_) {
        kind = kind_;
    }

    function isValidSignature(bytes32, bytes calldata) external returns (bytes4) {
        Kind k = kind;
        if (k == Kind.InfiniteLoop) {
            assembly {
                for { let i := 0 } 1 { i := add(i, 1) } {}
            }
        } else if (k == Kind.Reverts) {
            revert("bad signer");
        } else if (k == Kind.WrongMagic) {
            return 0xdeadbeef;
        } else if (k == Kind.ReturnBomb) {
            assembly {
                mstore(0, shl(224, 0x1626ba7e))
                return(0, 100000)
            }
        } else if (k == Kind.Short31) {
            assembly {
                mstore(0, shl(224, 0x1626ba7e))
                return(0, 31)
            }
        } else if (k == Kind.Short4) {
            assembly {
                mstore(0, shl(224, 0x1626ba7e))
                return(0, 4)
            }
        } else if (k == Kind.Empty) {
            assembly {
                return(0, 0)
            }
        } else if (k == Kind.NonCanonical) {
            assembly {
                mstore(0, or(shl(224, 0x1626ba7e), 1))
                return(0, 32)
            }
        } else {
            counter = counter + 1;
            return 0x1626ba7e;
        }
        return 0xffffffff;
    }
}

/// @dev Signer that tries to re-enter the registry (pre-encoded calldata) during signature validation.
/// If `magicIfReentrySucceeds` it only vouches when the re-entry succeeded; otherwise only when it failed.
contract ReentrantSigner {
    address public target;
    bytes public attackCd;
    bool public magicIfReentrySucceeds;

    function configure(address target_, bytes calldata cd, bool magicIfReentrySucceeds_) external {
        target = target_;
        attackCd = cd;
        magicIfReentrySucceeds = magicIfReentrySucceeds_;
    }

    function isValidSignature(bytes32, bytes calldata) external returns (bytes4) {
        (bool ok,) = target.call(attackCd);
        bool vouch = magicIfReentrySucceeds ? ok : !ok;
        return vouch ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}
