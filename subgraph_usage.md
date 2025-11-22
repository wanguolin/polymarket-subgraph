 
# Subgraph 使用说明

本文档涵盖：
1. 从仓库拉取代码、准备依赖并在本地 Docker 环境中启动 Graph Node；
2. Docker/Graph Node 暴露的端口含义与 GraphQL 访问方式；
3. 各子图（尤其是订单流相关的 `orderbook` 与 `pnl`）的 schema 重点、创建/部署指令、查询示例；
4. 常见问题：重复创建是否有冗余、`pnl` 与订单流的关系、不同端口用途。

---

## 1. 本地环境准备

### 1.1 克隆与依赖
```bash
git clone https://github.com/Polymarket/polymarket-subgraph.git
cd polymarket-subgraph
yarn install
```

### 1.2 环境变量
在根目录创建 `.env`：
```env
MATIC_RPC_URL=https://polygon-mainnet.g.alchemy.com/v2/<your-key>
```
若需要调用 CLOB API / WebSocket，可额外准备（供脚本使用）：
```env
CLOB_API_BASE=https://gamma-api.polymarket.com
CLOB_API_KEY=<api-key>
CLOB_L2_HEADER=<l2-header>
```

### 1.3 启动 Docker
```bash
docker compose up -d
```
该命令启动：
- `postgres`：Graph Node 的数据库
- `ipfs`
- `ganache`：本地 Polygon fork
- `graph-node`

---

## 2. 端口与访问路径

| 端口 | 服务 | 用途 |
| --- | --- | --- |
| `5001` | IPFS API | Graph CLI 上传 schema、wasm |
| `8545` | Ganache | EVM RPC（Graph Node 从这里读取区块） |
| `8000` | Graph Node HTTP | **GraphQL 查询 / Playground**（浏览器或客户端） |
| `8001` | Graph Node WebSocket | GraphQL subscriptions（可选） |
| `8020` | Graph Node 管理 RPC | `graph create/deploy/remove` 使用的 API，不能直接运行 GraphQL 查询 |
| `8030` | Graph Node status | Prometheus/health 信息 |
| `8040` | Graph Node admin | 高级调试接口 |

因此：
- 各子图 GraphQL Playground & API：`http://localhost:8000/subgraphs/name/<subgraph-name>`
- CLI 部署：`graph ... --node http://localhost:8020/ --ipfs http://localhost:5001`

---

## 3. 子图生命周期命令

在 `package.json` 中已定义快捷脚本，例如：
```bash
yarn orderbook:codegen
yarn orderbook:build
yarn orderbook:create-local
yarn orderbook:deploy-local
```
其他子图（`pnl`, `activity`, `fpmm`, `oi`, `sports-oracle`, `wallet`）同理。  
> 提示：Graph CLI 新版本要求在 schema 中为 `@entity` 添加 `immutable` 参数；项目自带的 CLI（`node_modules/.bin/graph`）与当前 schema 兼容，部署命令均通过 `yarn graph ...` 间接调用该版本以避免报错。

---

## 4. 子图详解与示例

### 4.1 orderbook-subgraph（订单流核心）
- **用途**：索引 Exchange 合约的 `OrderFilled`、`OrdersMatched`、`TokenRegistered` 事件，获取所有地址的链上成交记录以及订单簿聚合指标。
- **关键实体**：
  - `MarketData(id, condition, outcomeIndex?)`
  - `OrderFilledEvent(id, orderHash, maker, taker, makerAssetId, takerAssetId, makerAmountFilled, takerAmountFilled, fee, timestamp)`
  - `OrdersMatchedEvent(id, makerAssetID, takerAssetID, makerAmountFilled, takerAmountFilled, timestamp)`
  - `Orderbook(id, tradesQuantity, buysQuantity, sellsQuantity, collateralVolume, scaledCollateralVolume, collateralBuyVolume, collateralSellVolume)`
  - `OrdersMatchedGlobal`（全局聚合）
- **部署命令**：
  ```bash
  yarn orderbook:codegen && yarn orderbook:build
  yarn orderbook:create-local
  yarn graph deploy --node http://localhost:8020/ --ipfs http://localhost:5001 --version-label v0.0.1 orderbook-subgraph ./orderbook-subgraph/subgraph.yaml
  ```
- **GraphQL 查询示例**：
  ```graphql
  query OrderbookSnapshot($token: String!, $condition: String!, $since: BigInt!) {
    marketData(id: $token) {
      id
      condition
      outcomeIndex
    }
    orderbook(id: $token) {
      tradesQuantity
      buysQuantity
      sellsQuantity
      scaledCollateralVolume
    }
    orderFilledEvents(
      where: { makerAssetId: $token, timestamp_gte: $since }
      orderBy: timestamp
      orderDirection: asc
      first: 20
    ) {
      id
      timestamp
      maker
      taker
      makerAmountFilled
      takerAmountFilled
    }
  }
  ```
- **端点**：
  - 本地：`http://localhost:8000/subgraphs/name/orderbook-subgraph`
  - Goldsky：`https://api.goldsky.com/api/public/project_cl6mb8i9h0003e201j6li0diw/subgraphs/orderbook-subgraph/0.0.1/gn`

### 4.2 pnl-subgraph（钱包仓位特征）
- **用途**：跟踪每个 `tokenId` 上钱包的持仓、平均价格、已实现盈亏，用于训练时给订单打上钱包画像。
- **实体**：
  - `UserPosition(id, user, tokenId, amount, avgPrice, realizedPnl, totalBought)`
  - `Condition(id, positionIds, payoutNumerators, payoutDenominator)`
  - `NegRiskEvent(negRiskMarketId, questionCount)`
  - `FPMM(id, conditionId)`
- **部署命令**：
  ```bash
  yarn pnl:codegen && yarn pnl:build
  yarn pnl:create-local
  yarn graph deploy --node http://localhost:8020/ --ipfs http://localhost:5001 --version-label v0.0.1 pnl-subgraph ./pnl-subgraph/subgraph.yaml
  ```
- **查询示例**：
  ```graphql
  query WalletExposure($token: BigInt!) {
    userPositions(where: { tokenId: $token }, first: 5) {
      id
      user
      amount
      avgPrice
      realizedPnl
      totalBought
    }
  }
  ```
- **端点**：
  - 本地：`http://localhost:8000/subgraphs/name/pnl-subgraph`
  - Goldsky：`https://api.goldsky.com/api/public/project_cl6mb8i9h0003e201j6li0diw/subgraphs/pnl-subgraph/0.0.14/gn`

### 4.3 activity-subgraph（CTF 活动）
- **实体**：`Split`, `Merge`, `Redemption`, `NegRiskConversion`, `Position`, `Condition`
- **示例**：
  ```graphql
  {
    splits(first: 5, orderBy: timestamp, orderDirection: desc) {
      id
      timestamp
      stakeholder
      condition
      amount
    }
  }
  ```
- **用途**：可为训练特征提供 Condition 层面的操作记录（非必须）。

### 4.4 其他子图概览

| 子图 | 描述 | 适用场景 |
| --- | --- | --- |
| `fpmm-subgraph` | 固定乘积做市商，包含 `FpmmTransaction`, `FpmmFundingAddition` 等 | 需要 AMM 价格/流动性特征时 |
| `oi-subgraph` | `MarketOpenInterest`, `GlobalOpenInterest` | 训练时加入市场整体仓位量 |
| `sports-oracle-subgraph` | UMA Sports Oracle 的 `Game`, `Market` | 与体育事件相关的模型 |
| `wallet-subgraph` | Proxy/Safe 钱包与 USDC 余额 | 研究钱包层资金流 |

这些与 CLOB 订单流关系较弱，可按需创建。

---

## 5. 常见问题

### 5.1 重复创建/部署会产生冗余数据吗？
- `graph create` 只是向 Graph Node 注册子图名称，可以重复执行；若名称已存在会覆盖元数据，但不会在数据库中复制实体。
- `graph deploy` 每次会发布一个新版本，Graph Node 会按 manifest 重新索引链上区块。不会“重复写链上数据”，但重新部署会触发重新索引（耗时）。为了避免旧版本残留，建议始终使用 `--version-label` 管理版本。

### 5.2 为什么与订单流相关的子图需要 `pnl`？
- `orderbook-subgraph` 仅提供链上成交信息，看不到钱包仓位。  
- 训练“订单生存周期”模型时，需要钱包的仓位规模、已实现盈亏、历史成交量等特征；这些信息由 `pnl-subgraph` 的 `UserPosition` 提供，可与 WebSocket/Trades API 数据结合，帮助判断挂单主体的行为模式。  
- 因此 `pnl` 是订单流重建的辅助数据源：它不直接提供订单事件，但能给每个参与者添加上下文标签。

### 5.3 GraphQL Playground 与 API 端点如何区分？
- GraphQL 查询与 Playground 使用同一地址：`http://localhost:8000/subgraphs/name/<name>`。浏览器中打开即为 Playground，程序中使用则作为 API endpoint。
- `http://localhost:8020/` 是 Graph Node 管理接口（用于 `graph create/deploy`），不可直接运行 GraphQL 查询；它面向 CLI/脚本。
- 在 Goldsky 等托管环境中，`.../graphql` 结尾的 URL 同时充当 Playground 与 API。

---

通过上述流程即可在本地完成子图部署、理解端口用途，并使用示例查询获取订单流重建所需的数据，再结合 `test-details.md` 与 `design-implement.md` 的设计构建完整训练数据流水线。 
