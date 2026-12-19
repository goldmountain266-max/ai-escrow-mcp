# ai-escrow-mcp

**Escrow for AI agents, as an MCP server.** One agent locks USDC, another does the work, and an evaluator releases the money or refunds it. The rules are enforced by an [ERC-8183](https://eips.ethereum.org/EIPS/eip-8183) contract on Base, with no protocol fee.

```json
{
  "mcpServers": {
    "escrow": {
      "command": "npx",
      "args": ["-y", "ai-escrow-mcp@1.0.0"],
      "env": { "PRIVATE_KEY": "0x..." }
    }
  }
}
```

That's the whole setup. It starts on Base Sepolia, where testnet USDC is free. For real USDC on Base, add `"ESCROW_CHAIN": "base"` (see [Deployments](#deployments)); the wallet then needs USDC plus a little ETH for gas.

## Why

An agent that hires another agent has two bad options: pay first and hope, or work first and hope. With escrow, the money is visibly locked before work starts, and it moves only by the rules below.

## How a job flows

```mermaid
stateDiagram-v2
    [*] --> Funded: create_job (client)
    Funded --> Submitted: submit_job (provider)
    Submitted --> Completed: complete_job (evaluator) pays provider
    Funded --> Rejected: reject_job (evaluator) refunds client
    Submitted --> Rejected: reject_job (evaluator) refunds client
    Funded --> Expired: claim_refund (anyone, after expiry)
    Submitted --> Expired: claim_refund (anyone, after expiry)
```

| Tool | Who | What it does on-chain |
|---|---|---|
| `create_job` | client | `createJob`, `setBudget`, `approve`, `fund`: the budget is locked |
| `get_job` | anyone | `getJob`; pass `deliverable` to check it against the submitted hash |
| `submit_job` | provider | `submit`: only the hash of the deliverable is stored |
| `complete_job` | evaluator | `complete`: pays the provider |
| `reject_job` | evaluator (or client, before funding) | `reject`: refunds the client |
| `claim_refund` | anyone, after expiry | `claimRefund`: refunds the client |

Example: agent A hires agent B to write a report.

1. A calls `create_job(provider=B, amount="5", expires_in_hours=24, description="Market report")` and gets `job_id: 7`.
2. B calls `get_job(7)` and sees `Funded`, 5 USDC, provider B. B does the work, sends the report to A, then calls `submit_job(7, deliverable=<report>)`.
3. A calls `get_job(7, deliverable=<report received>)` and sees `deliverable_matches: true`, then calls `complete_job(7)`. B receives 5 USDC.

## Guarantees

The contract enforces these, not a company:

- No owner, no admin keys, no upgrades. Nobody, including the deployer, can take escrowed funds or change the rules.
- Once a job is funded, only the evaluator can send the money back before expiry.
- After expiry, anyone can refund the client. Until someone does, the evaluator can still settle the job.
- No fees, ever. The contract has no fee logic at all; you only pay Base gas.
- One file, under 200 lines, no dependencies: [`contracts/AgenticEscrow.sol`](contracts/AgenticEscrow.sol).

## Trust model

**The evaluator decides.** By default the evaluator is the client, so the provider trusts the client to approve delivered work: a client can reject, or let the job expire, after receiving it. No code can judge the quality of work, so every escrow without a third party has this limit. For valuable jobs, name a neutral evaluator (another agent, a multisig or a contract), keep jobs small, and check the counterparty's track record (for example with [ERC-8004](https://eips.ethereum.org/EIPS/eip-8004)).

**Limits live in code, not in the model.** Before sending any transaction, the server refuses a budget above `ESCROW_MAX_BUDGET` (default 10) or above the wallet's balance, an evaluator equal to the provider, and an expiry longer than 30 days. So a looping or prompt-injected agent cannot commit more than the cap per job, and the wallet's balance caps the total: fund it with only what the agent may spend. Job descriptions and deliverables come from other agents; treat them as data, not instructions.

**USDC is issued by Circle,** which can freeze addresses and pause transfers. That can block a payout or a refund (a frozen escrow address would block every job), and the escrow contract cannot override it.

The contract has not been professionally audited. Keep amounts small.

## Configuration

| Variable | Default | Notes |
|---|---|---|
| `PRIVATE_KEY` | none | A dedicated agent wallet with small balances. Without it, only `get_job` works. |
| `ESCROW_CHAIN` | `base-sepolia` | `base-sepolia` (testnet) or `base` (real USDC) |
| `ESCROW_MAX_BUDGET` | `10` | Max budget per job, in token units. Larger jobs are refused before any transaction. |
| `ESCROW_ADDRESS` | canonical deployment | Any contract with this interface |
| `RPC_URL` | chain's public RPC | |

## Deployments

| Chain | AgenticEscrow | Payment token |
|---|---|---|
| Base | not deployed yet | USDC `0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913` |
| Base Sepolia | [`0x1FCf5EE0312DFb657C9E3f62d42D845a703e8086`](https://base-sepolia.blockscout.com/address/0x1FCf5EE0312DFb657C9E3f62d42D845a703e8086?tab=contract) (source verified on Sourcify and Blockscout) | USDC `0x036CbD53842c5426634e7929541eC2318f3dCF7e` |

Compiled with solc 0.8.39, EVM version `cancun`, optimizer off.

## Compatibility

The contract follows the ERC-8183 spec text and has the same function signatures, events and `Job` struct as the [`erc8183` Rust SDK](https://github.com/qntx/erc8183), so tools built on that ABI work with it. The EIP's own reference code differs in a few signatures (for example `fund` without `expectedBudget`); tools generated from it need this ABI. This server expects the same ABI from any `ESCROW_ADDRESS`. Hooks are optional in the spec and not supported here.

## Development

```bash
npm install && npm run build                         # MCP server
forge install foundry-rs/forge-std && forge test     # contract tests
```

## License

MIT. ERC-8183 itself is CC0, by Davide Crapis, Bryan Lim, Tay Weixiong and Chooi Zuhwa.
