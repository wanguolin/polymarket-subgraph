
# 训练数据设计与实现方案

本文档描述如何围绕 `test-details.md` 中列举的 API / 数据源，在**本地 Docker 环境**中搭建一个最小可用的训练数据采集与加工流水线，并规划向 **Cloudflare D1 + Analytics Engine** 的迁移方案。设计细到可以直接转译为代码或脚本。

---

## 1. 目标与数据源角色

| 数据源 | 能力 | 说明 |
| --- | --- | --- |
| **Polymarket CLOB Trades REST (`GET /data/trades`)** | 获取身份认证账户的成交快照（taker 触发）及 `maker_orders` 细节 | 需要 L2 Header；用于锚定“快照时刻”以及补充 taker 视角中无法从链上看到的字段，如 `maker_orders` 队列顺序 |
| **CLOB WebSocket – Market Channel** | 广播所有订单创建/更新/取消/撮合事件 | 唯一可以实时看到“所有人订单生命周期”的渠道；消息需持久化 |
| **CLOB WebSocket – User Channel** | 广播当前 API key 的订单事件 | 仅补足自己账户的细节（如委托被拒绝）；可与 Market channel 事件去重 |
| **Orderbook Subgraph（本地 Graph Node + Goldsky Hosted）** | 链上 `OrderFilledEvent`、`OrdersMatchedEvent`、`MarketData`、`Orderbook` | 用于校验/补齐链上最终成交，能看到所有地址的 fill（但无 open/cancel） |
| **PNL / Positions Subgraph** | `UserPosition` 聚合 | 训练时可做钱包画像、仓位上下文 |

训练目标：基于上述多源数据构建 `order_lifecycle` 与 `feature_snapshot`，用于预测“在指定市场条件下新挂单的生存周期”。

---

## 2. 本地最小可用 POC 架构

### 2.1 组件一览
1. **现有 Docker Compose** (`docker compose up`)：提供 Ganache、Graph Node、Postgres、IPFS（来自仓库 `docker-compose.yml`）。
2. **SQLite (单机关系存储)**：存储主数据表（订单、生命周期、特征、任务状态）。
3. **时序数据库**：用于高频盘口/行情指标。推荐 **QuestDB**（自带 ILP 协议、Docker 容易）。
4. **Ingestion Worker（Node.js 或 Python 脚本）**：
   - 定时调用 Trades API；
   - 长连 WebSocket（Market + User）；
   - 调用 GraphQL（本地或 Goldsky）做回补；
   - 将事件落到 SQLite / QuestDB。
5. **Feature Builder（脚本或 SQL）**：周期性把原始事件加工成训练样本。

### 2.2 数据流步骤
1. **T0 快照**：根据 `SNAPSHOT_ANCHOR_UNIX` 调用 Trades API，并写入 `snapshot_trades` 表。
2. **实时事件**：WebSocket 收到 `orderCreated/orderUpdated/orderCancelled/orderMatched` 后写 `ws_events` 表，并推送关键指标到 QuestDB。
3. **链上回放**：GraphQL 查询 `orderFilledEvents`、`ordersMatchedEvents`，写 `subgraph_fills` 表，用于验证/补全 WebSocket 数据。
4. **特征构建**：结合 `ws_events`、`subgraph_fills`、`user_positions`，生成 `order_lifecycle`、`feature_snapshots`。
5. **训练样本输出**：对每个订单生成 `label = 成交时间 - 创建时间` 或“是否在 Delta 内成交”标记，并存入 `training_examples`。

---

## 3. 本地数据库部署与 Schema

### 3.1 SQLite

#### 部署
```bash
cd /home/intel/polymarket-subgraph
mkdir -p .data && cd .data
sqlite3 orderflow.db <<'SQL'
PRAGMA journal_mode=WAL;
SQL
```

#### Schema 设计

| 表名 | 关键字段 | 功能 |
| --- | --- | --- |
| `ingestion_state` | `id TEXT PRIMARY KEY`, `last_checkpoint TEXT` | 记录每类数据源的游标（如上次 GraphQL block、高度等） |
| `snapshot_trades` | `trade_id TEXT PK`, `market TEXT`, `maker_address TEXT`, `side TEXT`, `price NUMERIC`, `size NUMERIC`, `status TEXT`, `match_time INTEGER`, `raw JSON` | 保存 `GET /data/trades` 返回的快照；`raw` 存整个 payload |
| `ws_events` | `event_id TEXT PK`, `source TEXT`(market/user), `event_type TEXT`, `order_id TEXT`, `tx_hash TEXT`, `payload JSON`, `observed_at INTEGER` | WebSocket 原始事件日志 |
| `subgraph_fills` | `id TEXT PK`, `order_hash TEXT`, `maker TEXT`, `taker TEXT`, `maker_asset_id TEXT`, `taker_asset_id TEXT`, `maker_amount NUMERIC`, `taker_amount NUMERIC`, `fee NUMERIC`, `timestamp INTEGER`, `source TEXT`(local/hosted) | 链上成交 |
| `user_positions` | `id TEXT PK`, `user TEXT`, `token_id TEXT`, `amount NUMERIC`, `avg_price NUMERIC`, `realized_pnl NUMERIC`, `total_bought NUMERIC`, `snapshot_ts INTEGER` | 来自 PNL subgraph |
| `order_lifecycle` | `order_id TEXT PK`, `market TEXT`, `maker_address TEXT`, `side TEXT`, `price NUMERIC`, `size NUMERIC`, `created_ts INTEGER`, `cancelled_ts INTEGER`, `filled_ts INTEGER`, `fill_ratio NUMERIC`, `state TEXT`, `source_flags INTEGER` | 汇总生命周期 |
| `feature_snapshots` | `order_id TEXT PK`, `feature_ts INTEGER`, `features JSON`, `label_ready BOOLEAN` | 缓存特征
| `training_examples` | `example_id TEXT PK`, `order_id TEXT`, `label_type TEXT`, `label_value NUMERIC`, `features JSON`, `generated_ts INTEGER` | 真正喂给模型的数据 |

索引建议：
```sql
CREATE INDEX idx_ws_events_order_ts ON ws_events(order_id, observed_at);
CREATE INDEX idx_subgraph_fills_order_ts ON subgraph_fills(order_hash, timestamp);
CREATE INDEX idx_order_lifecycle_market_created ON order_lifecycle(market, created_ts);
```

### 3.2 时序数据库（QuestDB）

#### 部署
在 `docker-compose.yml` 新增服务（或单独运行）：
```yaml
questdb:
  image: questdb/questdb:latest
  container_name: polymarket-questdb
  ports:
    - "8812:8812"   # Postgres wire protocol
    - "9009:9009"   # Influx Line Protocol
    - "9000:9000"   # Web console
  volumes:
    - ./questdb:/var/lib/questdb
```
启动：`docker compose up questdb -d`

#### 表设计
在 QuestDB Web 控制台执行：
```sql
CREATE TABLE market_depth (
  ts TIMESTAMP,
  market STRING,
  outcome STRING,
  side STRING,         -- bid / ask
  price DOUBLE,
  size DOUBLE,
  best_level BOOLEAN
) timestamp(ts) PARTITION BY DAY;

CREATE TABLE trade_metrics (
  ts TIMESTAMP,
  market STRING,
  clob_token STRING,
  taker_side STRING,
  size DOUBLE,
  price DOUBLE,
  source STRING       -- ws/subgraph/trades_api
) timestamp(ts) PARTITION BY DAY;
```
QuestDB 负责承载高频数据（盘口深度、逐笔成交），训练前通过 SQL 下采样或导出。

---

## 4. 数据采集与整合流程（本地环境）

### 4.1 配置
1. `.env` 新增：
   ```
   CLOB_API_BASE=https://gamma-api.polymarket.com
   CLOB_API_KEY=...
   CLOB_L2_KEY=...
   ORDERBOOK_SUBGRAPH_LOCAL=http://localhost:8000/subgraphs/name/orderbook-subgraph
   ORDERBOOK_SUBGRAPH_HOSTED=https://api.goldsky.com/api/public/project_cl6mb8i9h0003e201j6li0diw/subgraphs/orderbook-subgraph/0.0.1/gn
   PNL_SUBGRAPH_HOSTED=https://api.goldsky.com/api/public/project_cl6mb8i9h0003e201j6li0diw/subgraphs/pnl-subgraph/0.0.14/gn
   ```
2. 为 Trades API 准备 L2 Header（参考官方文档）。

### 4.2 Anchor 快照（Trades API）
步骤：
1. 读取 `SNAPSHOT_ANCHOR_UNIX`，设 `before = anchor`, `after = anchor - anchor_window`（默认 600s）。
2. `curl -H 'X-API-Key:...' -H 'X-Polymarket-Proofs: ...'` 请求 `/data/trades?market=<MARKET_ID>&after=<...>`.
3. 对返回的每条 `Trade`：
   ```sql
   INSERT INTO snapshot_trades(trade_id, market, maker_address, side, price, size, status, match_time, raw)
   VALUES (?, ?, ?, ?, ?, ?, ?, ?, json(?))
   ON CONFLICT(trade_id) DO UPDATE SET raw=excluded.raw;
   ```
4. 在 `ingestion_state` 记录 `trades_snapshot_checkpoint = anchor`.

### 4.3 WebSocket 采集
1. 启动 Node/Python worker，分别连接 Market Channel、User Channel。保持心跳，断线自动重连。
2. 收到事件后执行：
   - 生成 `event_id = sha256(channel + seq + eventType + order_id)`;
   - 落 SQLite：`INSERT INTO ws_events(...) VALUES (...) ON CONFLICT(event_id) DO NOTHING`;
   - 若事件是盘口更新/成交，按 ILP 行协议写入 QuestDB，例如：
     ```
     market_depth,market=MARKET_ID,outcome=yes,side=bid price=0.45,size=1200,best_level=true 1700640000123456
     ```
3. 记录游标（如 `last_ws_seq_market`）于 `ingestion_state`。

### 4.4 Subgraph 回补
#### 4.4.1 Orderbook Subgraph
- 按 `test-details.md` 中的 `MarketAndBook`、`Orders` 查询：
  - `orderFilledEvents`（maker/taker 视角）
  - `ordersMatchedEvents`
  - `marketData` / `orderbook`
- 批量写入 `subgraph_fills`，`source = 'local' or 'hosted'`。
- 更新 `ingestion_state.orderbook_block = data._meta.block.number`.

#### 4.4.2 PNL Subgraph
- 查询 `userPositions(where: {tokenId: CLOB_TOKEN_ID})`.
- upsert 到 `user_positions`，`snapshot_ts = now`.

### 4.5 生命周期聚合
1. 按 `order_id` 关联：
   - 创建类事件：`ws_events.event_type in ('order_created','order_replaced')`
   - 取消类事件：`'order_cancelled'`
   - 成交流：`ws_events event_type='order_matched'` + `subgraph_fills.order_hash`
2. 规则：
   ```sql
   INSERT INTO order_lifecycle(order_id, market, maker_address, side, price, size,
                               created_ts, cancelled_ts, filled_ts, fill_ratio, state, source_flags)
   SELECT ... FROM (
     -- 解析 ws_events JSON，抽取字段
   )
   ON CONFLICT(order_id) DO UPDATE SET
     cancelled_ts = COALESCE(excluded.cancelled_ts, order_lifecycle.cancelled_ts),
     filled_ts    = COALESCE(excluded.filled_ts, order_lifecycle.filled_ts),
     fill_ratio   = GREATEST(order_lifecycle.fill_ratio, excluded.fill_ratio),
     state        = excluded.state;
   ```
   - `state` 取值：`created`, `partially_filled`, `filled`, `cancelled`, `expired`.
   - `source_flags` bitmask：`1 << 0` trades API, `1 << 1` market WS, `1 << 2` user WS, `1 << 3` subgraph。

### 4.6 特征与训练集
1. **特征提取**（每个 `order_id`）：
   - 价格偏离：`price - mid_price`（mid_price 由 QuestDB `market_depth` 下采样得出）。
   - 挂单量比：`size / top_of_book_size`.
   - 市场波动：过去 `Δt (e.g., 30s)` 内 `trade_metrics` 标准差。
   - 钱包行为：`user_positions` 中 `amount`、`realized_pnl`。
   - 系统状态：订单簇密度（单位时间订单数）。
2. 将特征写入 `feature_snapshots`：
   ```sql
   INSERT INTO feature_snapshots(order_id, feature_ts, features, label_ready)
   VALUES (?, ?, json(?), FALSE)
   ON CONFLICT(order_id) DO UPDATE SET features = excluded.features, feature_ts = excluded.feature_ts;
   ```
3. **生成标签**：
   - 生存时间：`label_value = COALESCE(filled_ts, cancelled_ts, now) - created_ts`.
   - 分类标签：`label_type='filled_in_30s'`，`label_value = CASE WHEN filled_ts - created_ts <= 30 THEN 1 ELSE 0 END`.
   - 更新 `training_examples` 并将 `feature_snapshots.label_ready = TRUE`.

4. **导出**：`sqlite3 orderflow.db "SELECT ... FROM training_examples WHERE generated_ts >= ?" > training.csv`

---

## 5. 迁移到 Cloudflare D1 + Analytics Engine

### 5.1 架构差异
| 本地 | 云端 |
| --- | --- |
| SQLite | Cloudflare **D1**（SQLite 兼容） |
| QuestDB | **Analytics Engine (AE)**（列式时序，SQL API） |
| Node/Python 长驻脚本 | Cloudflare **Workers + Durable Objects**（处理 WebSocket & Cron 任务） |
| 本地 Docker | Cloudflare Workers KV / R2 用于备份 (可选) |

### 5.2 D1 迁移步骤
1. 在 `wrangler.toml` 中配置：
   ```toml
   [[d1_databases]]
   binding = "DB"
   database_name = "orderflow"
   database_id = "<uuid>"
   ```
2. 导出本地 schema：`sqlite3 orderflow.db ".schema" > schema.sql`
3. 创建迁移脚本（D1 支持原生 SQLite 语法），并在 `wrangler d1 execute orderflow --file=schema.sql` 执行。
4. 数据迁移：
   - 小规模可使用 `sqlite3 orderflow.db .dump > dump.sql`，在 D1 执行；
   - 或编写 Worker job，从本地通过 HTTPS 推送 JSON，再在 Worker 中写入 D1。

### 5.3 Analytics Engine
1. 创建表：
   ```bash
   wrangler analytics disable
   wrangler analytics enable
   wrangler analytics aggregate \
     --sql "CREATE TABLE market_depth (...);"  # AE SQL 语法同 Presto/ClickHouse 风格
   ```
2. Workers 中使用 `fetch('https://api.cloudflare.com/client/v4/accounts/<id>/analytics_engine/write', ...)` 写入 NDJSON，每条记录包含表名。
3. 对应地，把本地 QuestDB 指标写入逻辑迁移为 Worker -> AE API。

### 5.4 WebSocket 订阅（Workers + DO）
1. 创建 Durable Object `OrderFlowHub`：
   - 在 `fetch` 中处理 `/ws/market`、`/ws/user` 路径，升级 WebSocket；
   - 由 DO 对 CLOB WebSocket 保持单一连接，接收到消息后广播给所有 Worker 实例，并写入 D1 / AE。
2. Worker 逻辑：
   - `Scheduled` 事件： Cron Job 调用 Subgraph/Trades API，并写入 D1。
   - `Alarm`/`Durable Object storage` 保存游标（与 `ingestion_state` 等价）。
3. 将 secrets（API key、L2 Header）通过 `wrangler secret put` 存入 Workers。

### 5.5 Cloudflare 环境流程
1. **Trades Snapshot**：`Scheduled Worker` -> `fetch(CLOB_REST)` -> 写 `DB.prepare("INSERT ...")`.
2. **WebSocket**：客户端 → Worker → DO，与 CLOB WS 保持连接；DO 将事件写 AE (`/write` API) 与 D1 (`env.DB.prepare` 执行)。
3. **Subgraph Queries**：`Scheduled Worker` 调用 Goldsky endpoints，把 `orderFilledEvents` 等 upsert 至 D1。
4. **特征与训练输出**：
   - 直接在 D1 中运行 SQL（`env.DB.prepare`)；
   - 或通过 **Workers AI / external job** 拉取 D1 数据，推送至存储 (R2) 供训练。

---

## 6. 实施顺序与验证

1. **本地阶段**
   1. 启动 Docker (`docker compose up`) + QuestDB。
   2. 初始化 SQLite schema。
   3. 跑脚本完成一次 Trades Snapshot + Subgraph 回补，验证 `order_lifecycle` 是否生成。
   4. 接入 WebSocket，检查 QuestDB/SQLite 是否持续写入。
   5. 运行 SQL 导出训练样本，进行基线模型训练。

2. **云端阶段**
   1. 用 D1 迁移脚本创建 schema。
   2. 在 Workers 中实现与本地同逻辑的 ingestion & feature builder。
   3. 使用 Analytics Engine 替换 QuestDB，验证写入吞吐。
   4. 使用 DO 管理 WebSocket 连接，模拟断线恢复。
   5. 设计 CI/部署流程（wrangler publish + migrations）。

3. **验收指标**
   - 本地：`training_examples` 在 1 小时内累积 >N 条；QuestDB 中可查询到盘口曲线。
   - 云端：Workers 日志无 backpressure，D1 延迟 <50ms，AE 查询可恢复 24h 数据。

---

## 7. 后续扩展
1. **特征版本化**：在 `feature_snapshots` 中加入 `feature_version`，便于回溯。
2. **模型存储**：可将训练完成的模型 artifact 放在 R2，配合 Workers AI 推理。
3. **监控**：在 AE 中创建实时 dashboard（Grafana + AE SQL）。
4. **数据质量**：实现 checksum，对比 WebSocket 填写与 subgraph fill 是否一致。

以上设计既能在本地快速验证，又能平滑迁移到 Cloudflare 边缘环境，为训练“限价单生存周期”提供端到端的数据支撑。


