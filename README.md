# 扫码批次 UDP 隧道联调台

扫码端把样例批次经 UDP 隧道送到分拣中心。这是一个**本地联调页**：两条模拟隧道、
真实的本机 UDP 收发、可调载荷上限、可暂扣探包/数据回执，用来演练切线与补发。

## 快速启动

```bash
# 方式一：Docker Compose（推荐）
docker compose up --build
# 打开 http://127.0.0.1:8000

# 方式二：本地 Python
python3 -m pip install -r requirements.txt
python3 app.py
```

> 单容器、单 worker 即可：仿真状态和 UDP socket 都在进程内，gunicorn 用
> `--workers 1 --threads 8`，隧道事件循环跑在独立后台线程里。只运行一个副本，
> 多个容器之间不会共享仿真状态。容器以非 root 用户运行，仅使用本机 UDP 端口，
> 无需额外权限或挂载；`docker compose ps` 显示 healthy 即代表可用。

## 页面能做什么

- **两条隧道**（主 / 备）：各有一条滑块调整载荷上限，`应用上限` 立即生效。
- **启动样例批次**：默认 24 条记录，可改 1–120 条。
- **切线**：把当前线路切到另一条隧道，会**重新探测包长**。
- **暂扣**：`暂扣探包` / `暂扣数据回执` 待命，勾中后下一条对应包被扣下，在
  「暂扣区」点 `放行`。
- **显示**：发送端「当前确认包长」、进度、探包轨迹；中心「实收记录」列表。
- **事件日志**：暂扣/放行/丢弃/迟到回执等都能看到。

## 行为规则（也就是测试覆盖的约束）

| 规则 | 实现位置 |
| --- | --- |
| 每条隧道至少装得下一条记录 | `sim.MIN_LIMIT = 数据头 + 一条记录线长`，UI 下限即此值 |
| 超限的数据包静默丢弃 | `Simulation._transmit` 先比 `len(payload) > tunnel.limit`，直接丢并计数 |
| 探包按待测长度填充后发送，回执即真实通过长度 | `protocol.Probe.encode`、`ProbeAck.accepted_length` |
| 大包超时后按**已确认可通过**的包长重新分包 | `_measure` 二分探测 → `chunk(pending, limit)` |
| 只补发尚未确认的记录 | 每轮从 `batch_records - confirmed_ids` 重新取待发集合 |
| 补发改变分包，中心也只登记每条记录一次 | 中心按 `(batch_id, record_id)` 去重，重复只计数 |
| 每次切线都重新探测包长 | `switch_tunnel` 递增 epoch，旧探测立即作废 |
| 页面显示与补发只用最后一次切线的探测结果 | `_measure`/`_run_batch` 全程比对 `switch_epoch`，旧轮次结果丢弃 |
| 连续切线以最后受理的为准，且不等旧探包超时 | `switch_tunnel` 同步更新线路与 epoch，立即取消旧任务（短 grace） |
| 切回原线路也要重新探测 | 切回同样是一次切线，epoch 递增并重新 `_measure` |
| 继续传送同一批次时保留已确认进度 | 切线重启驱动时不清空 `confirmed_ids`，只发未确认记录 |
| 切线前暂扣的数据回执放行后仍然有效 | 回执只按 `batch_id` 校验，暂扣包保留原批号 |
| 切线期间启动新批次，在新线路上发完 | 新批次驱动读取当时 epoch，旧驱动被 epoch/run 双向隔离 |
| 完成/失败日志只记一次 | `_finalized` 按 `batch_id` 幂等 |
| 上一批的回执不能确认新批次的同号记录 | `_handle_data_ack` / `_on_data` 先比 `batch_id` |

探测从一个保证可用的下限（`MIN_LIMIT`）开始，再向上二分，找到最大能收到回执的
长度作为本轮确认包长；发送时每个数据包都保证 `packet_size <= confirmed_limit`。

### 切线语义

每受理一次切线（包括切回原线路）都会把内部的 `switch_epoch` 加一。正在进行的探包
立即作废，切线调用本身不等待旧探包超时；只有属于当前 epoch 的探测结果才能写入
「当前确认包长」、用于页面显示和后续补发。旧 epoch 的驱动、探包回执一律丢弃。

同一批次跨切线继续时，`confirmed_ids` 不重置，下一轮只补发中心尚未确认的记录。
切线前被暂扣的数据回执带着原 `batch_id`，放行后仍可确认该批次的记录。若切线期间
又启动了新批次，新批次在最后一次选定的线路上完成，完成/失败日志按批次只写一次，
上一批迟到的回执因 `batch_id` 不同而被忽略。

## 协议速览

见 `protocol.py` 顶部注释。单播 UDP，一条报文一个包：

- `0x01` 探包：magic + kind + probe id，尾部补零到待测长度；
- `0x02` 探包回执：probe id + 实际通过长度；
- `0x03` 数据包：batch id + nonce（轮次/包序）+ 记录数 + 记录（id + 载荷 + NUL）；
- `0x04` 数据回执：batch id + 本包已确认记录 id。

## 代码结构

```
app.py              Flask 路由与页面入口
sim.py              仿真核心：发射/接收、探测、分包、补发、暂扣、状态快照
tunnel.py           asyncio 事件循环线程 + UDP 端点封装
protocol.py         报文编解码与尺寸计算
templates/index.html 联调页
static/app.js       轮询 /api/state 并渲染、按钮交互
static/style.css    深色控制台样式
tests/test_simulation.py  行为测试（真实 UDP）
```

## HTTP API

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/state` | 完整状态快照（页面每 250ms 轮询） |
| GET | `/api/config` | 上下限、批大小范围 |
| POST | `/api/batch` | `{"size": 24}` 启动样例批次 |
| POST | `/api/tunnel/limit` | `{"tunnel":"primary","limit":160}` |
| POST | `/api/tunnel/active` | `{"tunnel":"backup"}` 切线 |
| POST | `/api/hold` | `{"tunnel":"primary","kind":"probe"\|"data_ack"}` 待命暂扣 |
| POST | `/api/hold/cancel` | 取消暂扣待命 |
| POST | `/api/release` | `{"id": 3}` 放行一个暂扣包；空 body 放行全部 |
| POST | `/api/reset` | 清空批次、中心记录、暂扣与统计（保留隧道上限） |

## 测试

```bash
python3 -m unittest discover -s tests -v
```

测试使用真实的本机 UDP 套接字，覆盖：基本批次、60B 极小上限、切线重探、
暂扣回执触发补发且不重复登记、暂扣探包迟到回执被忽略、超限静默丢弃后重发、
补发只带未确认记录、分包不丢记录，以及协议编解码。也覆盖连续切线只认最后一次、
切回原线路重新探测、切线不等旧探包超时、暂扣回执跨切线放行仍有效、切线期间启动
新批次只在新线路完成且日志只记一次、上一批回执不能确认新批次同号记录。
