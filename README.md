# Beldex Protocol

A privacy-preserving payment protocol for EVM chains, built on Solidity. It lets users deposit native coins (ETH/MATIC), hold them as **encrypted balances**, transfer them **confidentially and anonymously** on-chain, and redeem them back to native coins — all verified by zero-knowledge proofs, with no trusted setup.

The design follows the [Zether](https://eprint.iacr.org/2019/191.pdf) / Anonymous Zether family of protocols: ElGamal-encrypted account balances over the BN254 (alt_bn128) curve, Σ-protocol + Bulletproof-style range proofs, and an epoch-based account model.

## How It Works

### 1. Accounts are ElGamal ciphertexts, not plaintext balances

Instead of a `mapping(address => uint256)`, each account is identified by a public key `y = g^sk` (a BN254 curve point) and its balance `b` is stored as an ElGamal ciphertext:

```
CL = g^b · y^r      (left component)
CR = g^r            (right component)
```

Only the holder of the secret key `sk` can decrypt: `g^b = CL / CR^sk`, then recover `b` by brute-forcing the discrete log over the small balance range (balances are capped at `MAX = 2^32 − 1` units, so this is feasible client-side; the contract also stores an `encGuess` hint per account to speed decryption up).

Homomorphism is what makes this work: ciphertexts can be **added** on-chain, so the contract can credit/debit accounts without ever learning the amounts.

### 2. Units

All amounts are expressed in *units* rather than wei. One unit = `unit` wei (set at deployment; the migration uses `10^16`, i.e. 0.01 ETH per unit). Deposits must be exact multiples of a unit, and any balance fits in 32 bits.

### 3. Epochs and the pending/rollover mechanism

To prevent front-running attacks (where an incoming transfer changes your balance mid-proof and invalidates it), time is split into **epochs** of `round_len` blocks (default 48; can be switched to seconds for testing via `round_base`).

- Every account has two slots: `acc` (available balance) and `pending` (funds received this epoch).
- Incoming credits (mints, transfers) always go into `pending`.
- On the first interaction with an account in a new epoch, `rollOver()` folds `pending` into `acc` (homomorphic point addition) and clears `pending`.
- Proofs are made against `acc` as of the current epoch, so they can't be invalidated by concurrent incoming payments.

Each proof is bound to the current epoch and includes a nonce `u = gEpoch^sk` (a deterministic per-epoch tag). The contract keeps a `nonce_set` that is cleared each epoch — replaying a proof, or a single key acting twice in one epoch, is rejected ("Nonce already seen"). This provides replay protection without revealing which account acted.

### 4. Operation lifecycle

**Register** — `register(y, c, s)`
A user generates a keypair `(sk, y)` and submits a Schnorr signature `(c, s)` over the contract address, proving knowledge of `sk`. The account is initialized with an encryption of zero.

**Mint (deposit)** — `mint(y, unitAmount, encGuess)` (payable)
The user sends native coin; the contract verifies `msg.value` matches `unitAmount × unit` and homomorphically adds `g^amount` to the account's pending ciphertext. Deposits are public (the chain sees `msg.value`), but from this point on the balance is hidden.

**Transfer** — `transfer(C, D, y, u, proof)`
The heart of the protocol. The sender picks an **anonymity set** `y[]` — a ring of N public keys that includes the true sender, the true receiver, and decoys. For each participant `i` they build a ciphertext `(C[i], D)`:

- the sender's ciphertext encrypts `−(amount + fee)`,
- the receiver's encrypts `+amount`,
- every decoy's encrypts `0`.

The contract homomorphically applies `(C[i], D)` to *all* N accounts, then calls `BeldexTransfer.verify()` with a zero-knowledge proof showing, without revealing which index is which:

1. the ciphertexts are well-formed and balance to zero (nothing created or destroyed, minus fee),
2. the sender knows `sk` for one of the keys,
3. the sender's *remaining* balance is non-negative (Bulletproof-style range proof),
4. the transferred amount is in range.

An outside observer sees only that "someone in this ring paid someone in this ring an unknown amount." The `TransferOccurred` event lists the ring, nothing more.

**Redeem (withdraw)** — `redeem(y, unitAmount, u, proof, encGuess)`
The user publicly declares an amount to withdraw. The contract homomorphically debits the account, and `BeldexRedeem.verify()` checks a zero-knowledge proof that the remaining balance is still non-negative (32-bit range proof) and that the caller owns the account. The proof statement is bound to `msg.sender`, so a proof can't be stolen from the mempool and replayed by another address. Native coin is then sent to the caller.

### 5. Proof verification internals

Verification is split across three contracts to stay under contract size limits:

- **`BeldexIP`** — a Bulletproofs **inner-product argument** verifier. This is the log-sized core that compresses the range proofs; it ships with 64 hard-coded generator points `gs(i)`/`hs(i)` (nothing-up-my-sleeve parameters, no trusted setup).
- **`BeldexRedeem`** — verifies redeem statements: a Σ-protocol proving knowledge of `sk` and correct nonce, combined with a 32-bit range proof on the post-withdrawal balance, delegating the inner product to `BeldexIP`.
- **`BeldexTransfer`** — verifies transfer statements: a "many-out-of-many" anonymous Σ-protocol over the ring (permutation polynomials evaluated over a 2^28-th root of unity), plus a 64-bit combined range proof (32 bits for remaining balance, 32 for amount), again delegating to `BeldexIP`.

All challenges are derived via Fiat–Shamir (`keccak256` over the statement and prior commitments), making the proofs non-interactive.

### 6. Elliptic-curve layer

`Utils.sol` implements BN254 group arithmetic using the EVM precompiles:

- `0x05` (modexp) for exponentiation mod the group/field order,
- `0x06` (EC add) and `0x07` (EC scalar mul) for curve operations,
- `mapInto()` hashes arbitrary seeds to curve points (used to derive per-epoch generators),
- fixed generators `g` and `h` for Pedersen/ElGamal commitments.

### 7. Fees and administration

The deployer becomes the `beldex_agency` admin, who can set the transfer fee (default 1/5), redeem fee (default 1/100), epoch length, unit size, and successor admin, and can withdraw accumulated fees. The contract also tracks public aggregate stats (`balance_log`, `users_log`, `deposits_log`, etc.) — totals only, never individual balances.

## Contract Map

| Contract | Role |
|---|---|
| `Utils.sol` | BN254 curve & scalar arithmetic library (EVM precompiles) |
| `BeldexIP.sol` | Bulletproofs inner-product argument verifier + fixed generators |
| `BeldexRedeem.sol` | ZK verifier for withdrawals (Σ-protocol + 32-bit range proof) |
| `BeldexTransfer.sol` | ZK verifier for anonymous transfers (ring proof + 64-bit range proof) |
| `BeldexBase.sol` | Account state, epochs/rollover, registration, mint/redeem logic, fees, admin |
| `BeldexETH.sol` | Public entry point for native coin: `mint`, `transfer`, `redeem` |
| `Migrations.sol` | Standard Truffle migrations bookkeeping |

Deployment order (see `migrations/2_deploy_contracts.js`): `Utils` and `BeldexIP` → `BeldexRedeem` and `BeldexTransfer` (pointed at `BeldexIP`) → `BeldexETH` (pointed at both verifiers, with `unit = 10^16` wei).

## Getting Started

### Prerequisites

- Node.js and npm
- [Truffle](https://trufflesuite.com/) (`npm i -g truffle`)
- A local chain such as Ganache for development

### Install

```bash
npm install
```

### Compile

```bash
truffle compile
```

Compiles with solc `0.7.6` (ABIEncoderV2).

### Deploy

```bash
# Local Ganache on port 7545
truffle migrate --network development

# Polygon Mumbai testnet
truffle migrate --network maticmumbai

# Polygon mainnet
truffle migrate --network maticmainnet
```

Configured networks live in `truffle-config.js`. **Do not commit real mnemonics or RPC keys** — load them from an untracked file or environment variables.

### Interacting

On-chain contracts only *verify* proofs; they cannot create them. A client (e.g. a web3 wallet integration) is required to:

1. generate keypairs and Schnorr registration signatures,
2. track and decrypt account ciphertexts,
3. build transfer/redeem zero-knowledge proofs and serialize them into the `bytes proof` format the verifiers expect (`unserialize()` defines the layout).

The proving side mirrors the verifier structures (`Statement` / `Proof` structs in `BeldexTransfer` and `BeldexRedeem`).

## Privacy Properties

| Property | Guarantee |
|---|---|
| Balance privacy | Balances are ElGamal ciphertexts; only the key holder can decrypt |
| Amount privacy | Transfer amounts never appear on-chain |
| Sender/receiver anonymity | Hidden within the chosen anonymity set (ring) |
| Integrity | ZK proofs enforce conservation of funds and non-negative balances |
| Replay protection | Epoch-bound nonces; redeem proofs bound to `msg.sender` |
| Trust assumptions | No trusted setup; hard-coded generators; admin controls fees/parameters only |

Deposits and withdrawals are inherently public (native coin moves on-chain); privacy applies to everything in between.

## License

ISC (package) / MIT (contract sources).
