如果你需要的是 CoinGecko 的接入信息，核心就这几项。

**常用入口**
- 官网：[https://www.coingecko.com/zh](https://www.coingecko.com/zh)
- API 文档：[https://docs.coingecko.com/](https://docs.coingecko.com/) （当前镜像入口 [https://coingecko.mintlify.app/](https://coingecko.mintlify.app/) ）
- 免费 Demo Key 申请：[https://www.coingecko.com/en/api](https://www.coingecko.com/en/api)

**免费额度与鉴权**
- Demo（免费）计划：每分钟 100 次调用、每月 10,000 次上限，可用接口是完整接口的子集
- 付费计划起价每月 35 美元
- Demo 走 `[https://api.coingecko.com/api/v3](https://api.coingecko.com/api/v3)`，请求头带 `x-cg-demo-api-key`；Pro 走 `[https://pro-api.coingecko.com/api/v3](https://pro-api.coingecko.com/api/v3)`，请求头改 `x-cg-pro-api-key`

**最小可用示例**

```bash
curl -H "x-cg-demo-api-key: 你的KEY" \
  "[https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd](https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd)"
```

Python 版本：

```python
import requests

URL = "[https://api.coingecko.com/api/v3/coins/markets](https://api.coingecko.com/api/v3/coins/markets)"
params = {"vs_currency": "usd", "order": "market_cap_desc", "per_page": 10, "page": 1}
r = requests.get(URL, params=params, headers={"x-cg-demo-api-key": "你的KEY"}, timeout=10)
print(r.json())
```

两个最常用的接口：`/simple/price` 查单币价格，`/coins/markets` 拉排行与市值等字段。

再提醒一句：这些数据接口只适合做技术学习或数据展示，虚拟货币交易炒作在国内不受法律保护，别拿它去参与实盘交易。如果你其实是想查某个币的行情、还是要接进某个项目里，告诉我具体场景，我按那个来给方案。