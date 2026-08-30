// SPDX-License-Identifier: MIT
pragma solidity 0.7.6;
pragma experimental ABIEncoderV2;

import "./Utils.sol";
import "./BeldexTransfer.sol";
import "./BeldexRedeem.sol";


contract BeldexBase {

    using Utils for uint256;
    using Utils for Utils.G1Point;

    /*
       Max units that can be handled by beldex.
    */
    uint256 public constant MAX = 2**32-1;

    /* 
       The # of tokens that constitute one unit.
       Balances, mints, redeems, and transfers are all interpreted in terms of unit, rather than token. 
    */
    uint256 public unit; 

    uint256 public round_len = 48; 
    uint256 public round_base = 0; // 0 for block, 1 for second (usually just for test)


    address payable public beldex_agency; 

    uint256 public redeem_fee_numerator = 1;
    uint256 public redeem_fee_denominator = 100;
    uint256 public transfer_fee_numerator = 1;
    uint256 public transfer_fee_denominator = 5;
    
    BeldexTransfer beldex_transfer;
    BeldexRedeem beldex_redeem;

    uint256 public balance_log = 0;
    uint256 public users_log = 0;
    uint256 public redeem_fee_log = 0;
    uint256 public transfer_fee_log = 0;
    uint256 public deposits_log = 0;
    uint256 public mint_count_log = 0;
    


    mapping(bytes32 => Utils.G1Point[2]) acc; // main account mapping
    mapping(bytes32 => Utils.G1Point[2]) pending; // storage for pending transfers
    mapping(bytes32 => uint256) public last_roll_over;
    // PERFORMANCE / DoS: replaces `bytes32[] nonce_set`, which was scanned linearly on
    // every redeem and every transfer. The original comment on that array read "would be
    // more natural to use a mapping, but they can't be deleted / reset!" — the reset is
    // what the epoch key solves. Nonces only ever need to be unique *within* an epoch,
    // so keying the mapping by epoch makes the previous epoch's entries unreachable
    // without deleting anything, and lookups become O(1).
    //
    // The linear scan was a griefing vector: an attacker submitting many cheap
    // same-epoch operations grew the array until the scan pushed every subsequent
    // redeem/transfer in that epoch over the block gas limit, locking honest users out
    // of their funds until the epoch rolled. `delete nonce_set` was also itself
    // unbounded-cost, so the reset could become impossible to execute for the same
    // reason.
    mapping(uint256 => mapping(bytes32 => bool)) internal nonce_seen;
    uint256 public last_global_update = 0;

    mapping(bytes32 => bytes) guess;

    event TransferOccurred(Utils.G1Point[] parties); 
    event LogUint256(string label, uint256 indexed value);

    constructor(address _transfer,address _redeem, uint256 _unit) {
        beldex_agency = payable(msg.sender);
        beldex_transfer = BeldexTransfer(_transfer);
        beldex_redeem = BeldexRedeem(_redeem);
        unit = _unit;

    }

    function toUnitAmount(uint256 nativeAmount) internal view returns (uint256) {
        require(nativeAmount % unit == 0, "Native amount must be multiple of a unit.");
        uint256 amount = nativeAmount / unit;
        require(0 <= amount && amount <= MAX, "Amount out of range."); 
        return amount;
    }

    function toNativeAmount(uint256 unitAmount) internal view returns (uint256) {
        require(0 <= unitAmount && unitAmount <= MAX, "Amount out of range");
        return unitAmount * unit;
    }

    function setRedeemFeeStrategy(uint256 numerator, uint256 denominator) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change redeem fee strategy.");
        redeem_fee_numerator = numerator;
        redeem_fee_denominator = denominator;
    }

    function setTransferFeeStrategy(uint256 numerator, uint256 denominator) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change transfer fee strategy.");
        transfer_fee_numerator = numerator;
        transfer_fee_denominator = denominator;
    }



    function setRoundBase (uint256 _round_base) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change round base.");
        // SECURITY: only 0 (block height) and 1 (timestamp) are handled by `rollOver`,
        // which reverts with "Invalid round base." on anything else. Since `rollOver` is
        // on the path of every deposit, transfer and withdraw, accepting an out-of-range
        // value here bricked the entire contract for all users until an admin noticed
        // and set it back — a full denial of service reachable by a single admin typo,
        // with user funds locked in the meantime. Validate at the setter, where the
        // mistake is still cheap to reject.
        require(_round_base == 0 || _round_base == 1, "[Beldex] round_base must be 0 (block) or 1 (second).");
        round_base = _round_base;
    }

    function setRoundLen (uint256 _round_len) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change round length.");
        // HARDENING (defence in depth, not an exploitable bug): reject zero explicitly.
        // A zero `_round_len` does not currently brick the contract, because the
        // `block.number / _round_len` on the next line panics on division by zero and
        // reverts the whole call before the new value is committed. That behaviour is
        // incidental rather than intended: it depends on the order of these two
        // statements, so reordering or refactoring this function would silently turn a
        // typo into a permanent denial of service (every `rollOver` divides by
        // `round_len`, and deposit, transfer and withdraw all call it). An explicit
        // require makes the invariant part of the contract and returns a readable
        // reason string instead of an opaque arithmetic panic.
        require(_round_len > 0, "[Beldex] round_len must be non-zero.");
        round_len = _round_len;
        last_global_update = block.number / _round_len;
        // Nonces are now namespaced by epoch (see `nonce_seen`), so advancing
        // `last_global_update` is itself the reset — there is no array to clear.
    }

    function setUnit (uint256 _unit) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change unit.");
        unit = _unit;
    }

    function setBeldexAgency (address payable _beldex_agency) public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can change agency.");
        beldex_agency = _beldex_agency;
    }

    function withdraw () public {
        require(msg.sender == beldex_agency, "Permission denied: Only admin can withdraw the token.");
        beldex_agency.transfer(address(this).balance);
    }

    function register(Utils.G1Point memory y, uint256 c, uint256 s) public {
        // allows y to participate. c, s should be a Schnorr signature on "this"
        Utils.G1Point memory K = Utils.g().pMul(s).pAdd(y.pMul(c.gNeg()));
        uint256 challenge = uint256(keccak256(abi.encode(address(this), y, K))).gMod();
        require(challenge == c, "Invalid registration signature!");
        bytes32 yHash = keccak256(abi.encode(y));
        require(!registered(yHash), "Account already registered!");

        pending[yHash][0] = y;
        pending[yHash][1] = Utils.g();

        users_log = users_log + 1;
    }

    function registered(bytes32 yHash) public view returns (bool) {
        Utils.G1Point memory zero = Utils.G1Point(0, 0);
        Utils.G1Point[2][2] memory scratch = [acc[yHash], pending[yHash]];
        return !(scratch[0][0].pEqual(zero) && scratch[0][1].pEqual(zero) && scratch[1][0].pEqual(zero) && scratch[1][1].pEqual(zero));
    }
    function getBalance(Utils.G1Point[] memory y) view public returns (Utils.G1Point[2][] memory accounts) {
        uint256 size = y.length;
        accounts = new Utils.G1Point[2][](size);
        for (uint256 i = 0; i < size; i++) {
            bytes32 yHash = keccak256(abi.encode(y[i]));
            accounts[i] = acc[yHash];
            Utils.G1Point[2] memory scratch = pending[yHash];
            accounts[i][0] = accounts[i][0].pAdd(scratch[0]);
            accounts[i][1] = accounts[i][1].pAdd(scratch[1]);
        }
    }

    function getAccountState (Utils.G1Point memory y) public view returns (Utils.G1Point[2] memory y_available, Utils.G1Point[2] memory y_pending) {
        bytes32 yHash = keccak256(abi.encode(y));
        y_available = acc[yHash];
        y_pending = pending[yHash];
        return (y_available, y_pending);
    }

    function getGuess (Utils.G1Point memory y) public view returns (bytes memory y_guess) {
        bytes32 yHash = keccak256(abi.encode(y));
        y_guess = guess[yHash];
        return y_guess;
    }

    function rollOver(bytes32 yHash) internal {
        uint256 e = 0;
        if (round_base == 0)
            e = block.number / round_len;
        else if (round_base == 1)
            e = block.timestamp / round_len;
        else
            revert("Invalid round base.");

        if (last_roll_over[yHash] != e) {
            Utils.G1Point[2][2] memory scratch = [acc[yHash], pending[yHash]];
            acc[yHash][0] = scratch[0][0].pAdd(scratch[1][0]);
            acc[yHash][1] = scratch[0][1].pAdd(scratch[1][1]);
            delete pending[yHash];
            last_roll_over[yHash] = e;
        }
        if (last_global_update < e) {
            last_global_update = e;
            // Advancing the epoch is the reset: `nonce_seen` is keyed by
            // `last_global_update`, so entries from earlier epochs are no longer
            // consulted. This replaces an unbounded `delete nonce_set`.
        }
    }

    function mintBase(Utils.G1Point memory y, uint256 amount, bytes memory encGuess) internal {

        require(amount <= MAX && balance_log + amount <= MAX, "[Beldex mint] Mint pushes contract past maximum value.");
        balance_log += amount;
        deposits_log += amount;
        mint_count_log += 1;

        bytes32 yHash = keccak256(abi.encode(y));
        require(registered(yHash), "[Beldex mint] Account not yet registered.");
        rollOver(yHash);

        Utils.G1Point memory scratch = pending[yHash][0];
        scratch = scratch.pAdd(Utils.g().pMul(amount));
        pending[yHash][0] = scratch;

        guess[yHash] = encGuess;
    }

    function redeemBase(Utils.G1Point memory y, uint256 amount, Utils.G1Point memory u, bytes memory proof, bytes memory encGuess) internal {

        require(balance_log >= amount, "[Beldex redeem] Failed: Invalid redeem amount.");
        balance_log -= amount;
        

        bytes32 yHash = keccak256(abi.encode(y));
        require(registered(yHash), "[Beldex redeem] Account not yet registered.");
        rollOver(yHash);

        Utils.G1Point[2] memory scratch = pending[yHash];
        pending[yHash][0] = scratch[0].pAdd(Utils.g().pMul(amount.gNeg()));

        scratch = acc[yHash]; // simulate debit of acc---just for use in verification, won't be applied
        scratch[0] = scratch[0].pAdd(Utils.g().pMul(amount.gNeg()));
        bytes32 uHash = keccak256(abi.encode(u));
        // O(1) replay check against the current epoch's nonce set, replacing a linear
        // scan whose cost grew with every operation in the epoch. Semantics are
        // unchanged: the proof at the end of this function binds `last_global_update`,
        // so a nonce is only ever valid for the epoch it is recorded under.
        require(!nonce_seen[last_global_update][uHash], "[Beldex redeem] Nonce already seen!");
        nonce_seen[last_global_update][uHash] = true;

        guess[yHash] = encGuess;

        BeldexRedeem.Statement memory beldex_stm = beldex_redeem.wrapStatement(scratch[0], scratch[1], y, last_global_update, u, msg.sender);
        BeldexRedeem.Proof memory beldex_proof = beldex_redeem.unserialize(proof);

        require(beldex_redeem.verify(beldex_stm, beldex_proof), "[Beldex redeem] Failed: verification!");
    }

}