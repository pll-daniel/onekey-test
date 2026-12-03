## Zerion API 数据大类（它主打**钱包地址视角、已经解码归一化**，不用自己解析ABI/合约）
> 支持：50+ EVM链 + Solana，统一 schema，是 Zerion App 背后同一套数据源

### 1. 钱包组合 / Portfolio（最常用）
- 钱包总资产估值（支持 USD/EUR 等法币计价）
- 资产分类占比：普通代币、DeFi仓位、NFT
- 按链拆分资产分布
- 1d 盈亏（绝对值+百分比变化）
- 入口：`/wallets/{address}/portfolio`

### 2. 同质化代币 Fungible Tokens
- 地址下各代币余额、估值
- 代币元数据：symbol、decimals、logo、合约地址
- 实时价格、历史K线/价格图表、市值
- 代币搜索

### 3. 归一化 DeFi 仓位（Zerion 强项）
> 覆盖 8000+ DeFi 协议，**已经解码抹平不同协议返回结构**
- LP 流动性仓位、借贷（存款/借款）、质押 staking、金库、农场奖励
- 仓位价值、未实现收益、债务、锁仓数量
- 协议名称、池子信息、奖励代币
> 不用自己对接 Uniswap/Aave/Compound 各自子图/合约

### 4. NFT 数据
- 钱包持有 NFT 列表、单条NFT详情
- 图片/视频资源、属性 traits、藏品集合信息
- 地板价 floor price、藏品基础统计

### 5. 交易历史（Decoded Transactions）
- 全量链上交易记录，**自动解析成可读动作**：swap、transfer、approve、mint、质押、赎回等
- 交易哈希、区块、时间、gas
- 可按类型/链/时间过滤分页，适合记账、税务工具

### 6. 链 & DApp 基础元信息
- 支持链列表、chain id、浏览器链接
- DApp/协议基础档案、分类

### 7. Webhook 实时推送（不是查询接口，是事件通知）
- 订阅钱包地址，有新交易时主动推送事件，替代轮询

---
## ✅ 边界（它**不提供**什么，很重要）
1. 不提供链上原始 raw log、原始 trace（给你的是上层解释后的业务数据）
2. 不做订单簿、CEX 行情（只做链上资产）
3. 没有原生的链上标签/钱包风险打分（部分同类API有这个）
4. 不做链上NFT成交历史明细（只有地板价）

## 📌 一句话对比定位
- The Graph/Subgraph：原始合约事件，自己写解析
- Zerion API：**已经帮你解析归一好的钱包资产视图**，适合做资产看板、钱包、PnL 复盘、税务工具


# Zerion API 常用 Endpoint + curl / Python 示例
> Base URL：`[https://api.zerion.io/v1](https://api.zerion.io/v1)`
> 鉴权规则：**Basic Auth，用户名=API Key，密码为空串**，即 `base64(API_KEY:)`
> 获取 key：[https://dashboard.zerion.io](https://dashboard.zerion.io) 新建，key 前缀一般 `zk_`
> 示例地址：`0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045`（Vitalik）

## 公共参数通用说明
- `currency=usd/eur/eth`：计价货币，默认 usd
- `filter[positions]`：`no_filter / only_simple / only_defi`
- `page[size] / page[after]`：分页（交易、positions）

---
## 1. 获取钱包总仓位概览 portfolio（最常用）
Endpoint：`GET /wallets/{address}/portfolio`
返回：总资产、按类型分布（现货/存款/借贷/质押/锁定）、按链分布、24h盈亏

### curl
```bash
export ZERION_API_KEY="zk_xxxx"
curl -G "[https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/portfolio](https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/portfolio)" \
  -H "Accept: application/json" \
  -H "Authorization: Basic $(echo -n $ZERION_API_KEY: | base64)" \
  -d "currency=usd" \
  -d "filter[positions]=no_filter"
```

### Python (requests)
```python
import requests
import base64

API_KEY = "zk_xxxx"
addr = "0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045"

auth = base64.b64encode(f"{API_KEY}:".encode()).decode()
headers = {
    "Accept": "application/json",
    "Authorization": f"Basic {auth}"
}
params = {"currency": "usd", "filter[positions]": "no_filter"}

resp = requests.get(f"[https://api.zerion.io/v1/wallets/{addr}/portfolio](https://api.zerion.io/v1/wallets/{addr}/portfolio)", headers=headers, params=params)
print(resp.json())
```

---
## 2. 获取全量仓位 positions（代币+DeFi+LP+质押）
Endpoint：`GET /wallets/{address}/positions`
> 和 portfolio 区别：portfolio 是汇总，positions 是一条条明细仓位（Aave存款、Uniswap LP、stETH质押等，Zerion 已经归一解码）

curl
```bash
curl -G "[https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/positions](https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/positions)" \
  -H "Accept: application/json" \
  -H "Authorization: Basic $(echo -n $ZERION_API_KEY: | base64)" \
  -d "currency=usd" \
  -d "page[size]=50"
```

---
## 3. 解码后的交易历史 transactions（swap/approve/mint 自动翻译）
Endpoint：`GET /wallets/{address}/transactions`
> 重点优势：raw tx 自动翻译成可读动作，适合记账、税务、监控钱包异动

curl
```bash
curl -G "[https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/transactions](https://api.zerion.io/v1/wallets/0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045/transactions)" \
  -H "Accept: application/json" \
  -H "Authorization: Basic $(echo -n $ZERION_API_KEY: | base64)" \
  -d "currency=usd" \
  -d "page[size]=20"
```

---
## 4. 同质化代币查询 fungibles
### 4.1 搜索代币列表
`GET /fungibles`
```bash
curl -G "[https://api.zerion.io/v1/fungibles](https://api.zerion.io/v1/fungibles)" \
  -H "Accept: application/json" \
  -H "Authorization: Basic $(echo -n $ZERION_API_KEY: | base64)" \
  -d "currency=usd" \
  -d "search_query=USDC"
```
### 4.2 单代币详情 + 价格
`GET /fungibles/{fungible_id}`

### 4.3 代币K线
`GET /fungibles/{fungible_id}/charts`

---
## 5. NFT 持仓
`GET /wallets/{address}/nft-positions`
返回 NFT 图片、属性、藏品、地板价信息

---
## 6. 支持链列表（调试用）
`GET /chains`
```bash
curl "[https://api.zerion.io/v1/chains](https://api.zerion.io/v1/chains)" \
  -H "Accept: application/json" \
  -H "Authorization: Basic $(echo -n $ZERION_API_KEY: | base64)"
```

---
# Webhook（主动推送，非GET查询）
在 dashboard 配置 webhook 订阅地址，钱包有新交易时推送事件；
Header 带 `X-Signature` / `X-Timestamp` 用于验签，payload 包含解码交易事件

# 重要限制 & 踩坑清单
1. **Rate limit**：免费额度很低，正式业务要买套餐；429 返回代表限流
2. 返回是 JSON:API 规范（`data.attributes` 套一层），不是扁平json，解析注意
3. 不返回 raw trace / raw log；所有数据是 Zerion 业务层归一视图
4. Solana 支持，但字段和 EVM 有少量差异
5. 价格是快照估值，不是CEX盘口实时tick

# 可选：官方 SDK
npm 包 `zerion`，封装好的 client，不用手写 header：
```js
import { Zerion } from "zerion";
const z = new Zerion({ apiKey: "zk_xxxx" });
const portfolio = await z.wallets.getPortfolio(addr, { currency: "usd" });
```

如果你想要，我可以给你写一个**持续轮询钱包、把新交易入库、过滤swap/转账**的简易 Python 监控脚本。