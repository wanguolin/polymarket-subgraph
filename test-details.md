CLOB_TOKEN_ID=107064985435494333113391038470401719113272800530429703182710416066774068907304
MARKET_ID=0xe6bcc2f1dd025ce5e1833190f7c60a71171c94f805df55b9ab0ded695ec93565
SNAPSHOT_ANCHOR_UNIX=1763776455  # corresponds to 2025-11-22T01:54:15Z

---

## 1. Subgraph filtering for order-lifecycle reconstruction

| Subgraph | Key schema signals | Relevance to order flow |
| --- | --- | --- |
| `orderbook-subgraph` | `OrderFilledEvent`, `OrdersMatchedEvent`, `MarketData`, `Orderbook` expose fills + token registrations only (`orderbook-subgraph/schema.graphql`). | **Relevant.** Only place with chain-level fill data, but **no open-order/cancel events**, so reconstructing queue requires external data. |
| `activity-subgraph` | Entities limited to splits/merges/redemptions/neg-risk conversions (`activity-subgraph/schema.graphql`). | Not useful for CLOB order lifecycle. |
| `fpmm-subgraph` | Tracks AMM liquidity/trades via `FixedProductMarketMaker`, `FpmmTransaction`, etc. | AMM-oriented; no CLOB orders. |
| `oi-subgraph` | Only global/market open interest aggregates. | Insufficient granularity. |
| `pnl-subgraph` | `UserPosition` balances + realized PnL, no per-order traces. | Can infer exposures but not order queue. |
| `sports-oracle-subgraph` | UMA sports oracle games/markets metadata. | Unrelated. |
| `wallet-subgraph` | Proxy wallet metadata + USDC balances. | No order events. |

Hosted Polymarket subgraphs on Goldsky (orders, positions, activity, OI, PnL) expose the same schemas remotely, but their GraphQL playgrounds (see `https://docs.polymarket.com/developers/subgraph/overview#source`) are mainly for production data snapshots.

## 2. Environment verification

Docker services (ran `docker ps --format '{{.Names}}\t{{.Status}}'`):

```
cloudflared	Up About an hour
polymarket-subgraph_postgres_1	Up 15 hours
polymarket-subgraph_ganache_1	Up 15 hours
polymarket-subgraph_ipfs_1	Up 15 hours
polymarket-subgraph_graph-node_1	Up 15 hours
```

Subgraph endpoints:

* `orderbook-subgraph` responds: `curl -s -X POST http://localhost:8000/subgraphs/name/orderbook-subgraph -H 'Content-Type: application/json' -d '{"query":"{_meta{block{number}}}"}'` → `{"data":{"_meta":{"block":{"number":33605402}}}}`.
* `activity-subgraph` not yet deployed: `{"errors":[{"message":"deployment `activity-subgraph` does not exist"}]}`.

## 3. Order-flow reconstruction playbook

### 3.1 Strategy & feasibility

1. **Anchor snapshot (off-chain)** – Use the authenticated Polymarket trades endpoint `GET /<clob-endpoint>/data/trades` with filters (`market`, `maker_address`, `before`, `after`) to snapshot the queue from your vantage point. This endpoint returns taker-led fills, maker order hashes, side, size, fees, and maker legs for the authenticated user only. [(Trades API)](https://docs.polymarket.com/developers/CLOB/trades/trades)
2. **On-chain replay (orderbook subgraph)** – Stream `orderFilledEvents` and `ordersMatchedEvents` from the snapshot timestamp onward. These entities include maker/taker, asset IDs, and fill sizes for *all* counterparties once the fill hits the chain, so you can observe global trade flow but not open orders.
3. **User exposure labeling (PNL subgraph)** – Query `userPositions` by `tokenId` to join fills with wallets’ outstanding balances. This helps label market participants when reconstructing flows.
4. **Missing lifecycle events** – Neither local nor hosted orderbook subgraphs store `OrderCreated` or `OrderCancelled`. Queue position, remaining size, and cancel events are only available via the Market/User WebSocket channels (off-chain) [(docs)](https://docs.polymarket.com/developers/CLOB/websocket/user-channel). Therefore you cannot see resting orders (including your own) via GraphQL; you only observe fills and aggregated statistics.

### 3.2 Anchor timestamp

`date -u -d '1 hour ago' +%s` → `1763776455` (2025-11-22T01:54:15Z). Reuse this as `timestamp_gte` when replaying fills.

### 3.3 GraphQL steps (local vs hosted)

Hosted URLs: see Polymarket’s documentation [(Subgraph overview)](https://docs.polymarket.com/developers/subgraph/overview#source) which links to the Goldsky GraphQL playgrounds. Each step below includes the GraphQL query, schema expectation, and both test results.

#### Step A – Health check (`_meta`)

Query:

```
{ _meta { block { number } } }
```

Expectation: returns the highest synced block for the deployment.

| Environment | Result |
| --- | --- |
| Local (`http://localhost:8000/subgraphs/name/orderbook-subgraph`) | `{"data":{"_meta":{"block":{"number":33605402}}}}` |
| Hosted (`https://api.goldsky.com/.../orderbook-subgraph/0.0.1/gn`) | `{"data":{"_meta":{"block":{"number":79337720}}}}` |

#### Step B – Market metadata & aggregates (`orderbook-subgraph`)

Query:

```
query MarketAndBook($token:String!, $condition:String!){
  marketData(id:$token){ id condition outcomeIndex }
  conditionData: marketDatas(where:{condition:$condition}, first:10){
    id outcomeIndex
  }
  orderbook(id:$token){
    id tradesQuantity buysQuantity sellsQuantity
    collateralVolume scaledCollateralVolume
    collateralBuyVolume collateralSellVolume
  }
}
```

Schema expectation: `MarketData` ties a token to its condition/outcome; `Orderbook` aggregates fills/volumes for that token.

Variables: `{ "token": CLOB_TOKEN_ID, "condition": MARKET_ID }`

| Environment | Result |
| --- | --- |
| Local | `{"data":{"marketData":null,"conditionData":[],"orderbook":null}}` (token has not been registered in the Ganache snapshot). |
| Hosted | `{"data":{"marketData":{"id":"1070...7304","condition":"0xe6bc...3565","outcomeIndex":null},"conditionData":[{"id":"1070...7304","outcomeIndex":null},{"id":"6517...6527","outcomeIndex":null}],"orderbook":{"id":"1070...7304","tradesQuantity":"5654","buysQuantity":"3365","sellsQuantity":"2289","collateralVolume":"343553486913","scaledCollateralVolume":"343553.486913","collateralBuyVolume":"185459561754","collateralSellVolume":"158093925159"}}}` |

#### Step C – Post-anchor fills (`orderbook-subgraph`)

Query:

```
query Orders($token:String!,$since:BigInt!){
  makerFills: orderFilledEvents(
    where:{makerAssetId:$token,timestamp_gte:$since},
    orderBy:timestamp, orderDirection:asc, first:5){
      id timestamp orderHash maker taker makerAssetId takerAssetId
      makerAmountFilled takerAmountFilled fee
  }
  takerFills: orderFilledEvents(
    where:{takerAssetId:$token,timestamp_gte:$since},
    orderBy:timestamp, orderDirection:asc, first:5){
      id timestamp orderHash maker taker makerAssetId takerAssetId
      makerAmountFilled takerAmountFilled fee
  }
  matchesAsMaker: ordersMatchedEvents(
    where:{makerAssetID:$token,timestamp_gte:$since},
    orderBy:timestamp, orderDirection:asc, first:5){
      id timestamp makerAssetID takerAssetID makerAmountFilled takerAmountFilled
  }
  matchesAsTaker: ordersMatchedEvents(
    where:{takerAssetID:$token,timestamp_gte:$since},
    orderBy:timestamp, orderDirection:asc, first:5){
      id timestamp makerAssetID takerAssetID makerAmountFilled takerAmountFilled
  }
}
```

Schema expectation: `OrderFilledEvent` stores Exchange `OrderFilled` logs (maker/taker, asset ids, amounts, fee). `OrdersMatchedEvent` stores the paired maker/taker amounts per transaction hash.

Variables: `{ "token": CLOB_TOKEN_ID, "since": SNAPSHOT_ANCHOR_UNIX }`

| Environment | Result |
| --- | --- |
| Local | `{"data":{"makerFills":[],"takerFills":[],"matchesAsMaker":[],"matchesAsTaker":[]}}` |
| Hosted | `{"data":{"makerFills":[{"id":"0xc0ea...117e","timestamp":"1763779315","orderHash":"0xdfc0...117e","maker":"0xa61e...0abd","taker":"0x911e...64b4","makerAssetId":"1070...7304","takerAssetId":"0","makerAmountFilled":"100000000","takerAmountFilled":"12000000","fee":"0"}],"takerFills":[{"id":"0xc0ea...f27","timestamp":"1763779315","orderHash":"0xfc75...1f27","maker":"0x911e...64b4","taker":"0xc5d5...f80a","makerAssetId":"0","takerAssetId":"1070...7304","makerAmountFilled":"12000000","takerAmountFilled":"100000000","fee":"0"}],"matchesAsMaker":[],"matchesAsTaker":[{"id":"0xc0ea...5ea2","timestamp":"1763779315","makerAssetID":"0","takerAssetID":"1070...7304","makerAmountFilled":"12000000","takerAmountFilled":"100000000"}]}}` |

These fills prove that once the hosted indexer is synced you can observe everyone’s executions, but only after they hit the chain; the query does not expose resting orders.

#### Step D – User exposure (`pnl-subgraph`)

Query:

```
query UserToken($token:BigInt!){
  positions: userPositions(where:{tokenId:$token}, first:3){
    id user tokenId amount avgPrice realizedPnl totalBought
  }
}
```

Expectation: `UserPosition` aggregates balances per wallet for the token.

| Environment | Result |
| --- | --- |
| Local (`http://localhost:8000/subgraphs/name/pnl-subgraph`) | Subgraph not yet deployed → `{"errors":[{"message":"deployment `pnl-subgraph` does not exist"}]}` |
| Hosted (`https://api.goldsky.com/.../pnl-subgraph/0.0.14/gn`) | `{"data":{"positions":[{"id":"0x0043...d3a-1070...7304","user":"0x0043...d3a","tokenId":"1070...7304","amount":"6666665","avgPrice":"149999","realizedPnl":"0","totalBought":"6666665"}, {"id":"0x008f...b5e9-1070...7304", ...}, {"id":"0x0102...32af-1070...7304", ...}]}}` |

Use this to annotate which wallets currently hold positions after the observed fills.

### 3.4 Limitations recap

Observation from the schemas: there are no `OrderCreated` / `OrderCancelled` entities. As a result:

| Lifecycle step | Available via GraphQL? | Notes |
| --- | --- | --- |
| Open order placement / queue position | ❌ | Only emitted over the CLOB WebSocket channels before settlement. |
| Order cancellation or expiry | ❌ | Requires WebSocket feed; cancels are off-chain unless matched. |
| Fill attribution (maker/taker, fee) | ✅ (`orderFilledEvents`, `ordersMatchedEvents`) | Visible for all participants once mined; depends on indexer sync. |
| Portfolio/position deltas | ✅ (`userPositions` in pnl-subgraph) | Aggregated per wallet, delayed to subgraph sync. |
| Own historical fills | ✅ via Trades API + subgraph | Trades endpoint limited to authenticated account; subgraph shows everyone. |

## 4. Next steps / gaps

1. Seed the local Ganache instance with Polygon blocks containing the chosen `MARKET_ID`, or query the hosted orders subgraph to obtain historical `OrderFilledEvent` data.
2. Use the authenticated CLOB Trades REST endpoint to fetch the same timestamp window server-side, ensuring you capture taker-initiated trades even if the on-chain subgraph has not synced yet. [(docs)](https://docs.polymarket.com/developers/CLOB/trades/trades)
3. Subscribe to the Market + User WebSocket channels to observe order create/update/cancel deltas needed for queue reconstruction. [(docs)](https://docs.polymarket.com/developers/CLOB/websocket/user-channel)
4. Store the above outputs in a local datastore (e.g., block + event id) so you can replay order-flow states for the ML training job.