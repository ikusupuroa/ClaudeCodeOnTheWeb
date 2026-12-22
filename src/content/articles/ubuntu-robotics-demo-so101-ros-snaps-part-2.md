---
title: 從原型到量產的機器人示範（中）：加一個保護停止功能，再用 Landscape 部署到測試機群
pubDate: 2026-12-22
canonicalTitle: "Ubuntu for robotics demo part 2: how to manage robot fleets and updates on Ubuntu"
canonicalUrl: https://ubuntu.com/blog/ubuntu-for-robotics-demo-part-2-how-to-manage-robot-fleets-and-updates-on-ubuntu
canonicalAuthor: Florian Nebout
canonicalPubDate: 2026-12-17T07:57:26Z
sourceFeed: Ubuntu Blog
summary: 接續上一篇的兩支 SO-101 機械手臂，Canonical 示範怎麼在不動原有驅動與遙控的情況下，加裝一個獨立的保護停止 snap（so101-safety），先從 edge channel 在開發用機器人上驗證，再用 Landscape 分組部署到測試機群，並監控機群健康狀態。
takeaway: 這篇在回答「功能做好之後，怎麼送到很多台機器上」。做法是一個功能一個 snap，先在一台開發機用 edge channel 試，壞了就回復；沒問題再用 Landscape 按群組部署，正式出貨的機器留在 stable。原文沒有說明這個軟體停止功能的反應時間、失效時的行為或安全認證。
tags:
  - Robotics
  - Ubuntu
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

上一篇〈[用 ROS snap 在乾淨的 Ubuntu 上跑起兩支 SO-101 機械手臂](../ubuntu-robotics-demo-so101-ros-snaps-part-1/)〉解釋過 ROS、snap、interface，這裡只補這篇新出現的詞：

- **保護停止**（protective stop）：偵測到不安全的狀況時，暫停機器人的動作。
- **channel**（發布頻道）：Snap Store 裡同一個 snap 的不同成熟度版本。`edge` 是 CI/CD 剛建出來的開發版，`beta`／`candidate` 是整合與 QA 驗證中的版本，`stable` 是可以給客戶機群的版本。
- **content interface**（內容介面）：讓一個 snap 把自己的資料或設定開放給另一個 snap 使用。
- **Landscape**：Canonical 的系統管理與監控平台，隨 Ubuntu Pro 提供。
- **QA 機群**（QA fleet）：正式出貨前，用來驗證新版本的一群測試機器。

### 2. 值得注意的地方：新功能不用整套重發

原文指出，加新功能時，ROS 2 的開發流程沒有變：寫新節點、設定 launch 檔、在模擬環境驗證。團隊常卡住的是「怎麼打包、怎麼送到現場的機器人」。

如果整套機器人軟體是一個大容器或系統映像檔，只改一個小節點也要整包重建重發。原文認為，讓低階馬達驅動跟著上層功能一起更新，會增加發布風險：裝一個安全過濾器，不應該需要重送或重啟硬體控制迴圈。

所以示範裡是一個功能一個 snap：`so101-bringup` 管馬達驅動，`so101-teleop` 管遙控，這次新增的 `so101-safety` 管保護停止。

### 3. 保護停止怎麼接上去

`so101-safety` 訂閱 `/safety/protective_stop` 這個 topic（ROS 裡傳訊息的頻道）。一收到觸發訊號，它就讓跟隨者手臂維持在最後一個指令姿勢。

它透過一個叫 `safety-route` 的 content interface 公開自己的輸入 topic。原文說，因為兩個 snap 來自同一個發布者，安裝 `so101-safety` 時介面會自動連到 `so101-teleop`，再由連接時的 hook（自動執行的腳本）在執行期把遙控指令改道，先經過安全關卡。整個過程不用手動設定。

### 4. 操作步驟（原文的做法）

下面是原文的指令，本站沒有實測。前提是上一篇的 `so101-bringup` 和 `so101-teleop` 已經裝好。

先在一台開發用的機器人上，從 `edge` channel 安裝新功能：

```bash
sudo snap install so101-safety --channel=edge
```

原文說，它會以隔離的背景服務執行，和其他元件共用 `ros-jazzy-ros-base` 這個內容 snap。

還沒接相機之前，可以用 `ros2-cli` 這個 snap，手動發一個訊息到停止的 topic，邊遙控邊測：

```bash
sudo snap install ros2-cli
ros2 topic pub /safety/protective_stop std_msgs/msg/Bool "{data: true}"
```

觸發後，跟隨者手臂停住，領導者手臂仍然可以自由移動。整個過程沒有重開機器人，也沒有重新編譯套件。

如果 `edge` 版的行為不如預期，有兩個選擇，擇一即可，底下的驅動和遙控服務都不受影響。回復到前一版：

```bash
sudo snap revert so101-safety
```

或直接移除：

```bash
sudo snap remove so101-safety
```

### 5. 從一台到一群：Landscape

在一台機器人上 SSH 進去跑 `snap install`，拿來初次驗證沒有問題。原文指出，要在 20 台 QA 機器人或工廠裡 500 台量產機器上手動做，又慢又容易出錯，也很難稽核。

原文用 Landscape 解決這件事：

- 把機器人分成群組，例如 `dev-bench`、`qa-fleet`、`production-warehouse`，從同一個儀表板或 API 安排軟體上線。
- `so101-safety` 在開發機驗證通過後，對 `qa-fleet` 群組遠端安裝或更新 channel。
- 可以固定某個 snap 的版本，或讓不同群組追不同 channel。例如 QA 機群追 `beta` 或 `edge`，客戶的機器人留在 `stable`。
- 監控整個機群的 CPU、記憶體、磁碟使用量，追蹤 CVE 安全修補，管理 Ubuntu Pro 訂閱與合規狀態。
- 用 ROS 2 專用的 Landscape 腳本，查看 `/cmd_vel` 頻率、電池放電趨勢、目前的 ROS 2 節點和參數，取得服務記錄，不用逐台 SSH。

本站〈[用 core26 打包 ROS 2 Lyrical 機器人應用](../ros-2-lyrical-snap-core26/)〉談過 snap 在機器人上的打包方式。這篇補上的是打包完之後的部署。

### 6. 我的觀察與疑問

「先在一台上用 `edge` 試，壞了 `revert`，通過再放到 QA 群組」這個順序，一般的 Ubuntu 伺服器更新也可以借來用。差別在機器人更新出錯時，可能是手臂做出預期外的動作。

> **待確認**：示範的保護停止是過濾遙控指令的軟體功能。原文沒有說明它的反應時間、`so101-safety` 自己當掉時手臂會怎樣，也沒有提到任何機械安全認證。實際產品不應該只靠這一層。

> **待確認**：原文只示範觸發停止，沒有說明停止之後怎麼解除、恢復遙控。

> **待確認**：原文沒有說明機器人怎麼註冊到 Landscape，也沒有列出 Landscape 上的操作步驟或指令。

## 原文精華導讀

### 重點

- 第 1 集用兩支 SO-101 手臂、ROS 2 和兩個 snap 建好領導者—跟隨者遙控，目標機器上沒有編譯任何套件。
- 第 2 集從 `edge` channel 加入保護停止功能 `so101-safety`，在實體硬體上驗證，再用 Landscape 擴大到 QA 機群。
- 原文附有 YouTube 示範影片。

### 三個 snap 的分工

| snap | 做什麼 |
| --- | --- |
| `so101-bringup` | 馬達驅動 |
| `so101-teleop` | 遙控 |
| `so101-safety` | 保護停止：收到觸發訊號時，讓跟隨者手臂維持最後的指令姿勢 |

### 發布流程

| channel | 用途（原文的對應） |
| --- | --- |
| `edge` | CI/CD 的最新開發版，快速在硬體上測試 |
| `beta`／`candidate` | 整合與 QA 機群驗證 |
| `stable` | 可以給客戶機群 |

### 下一集

原文預告第 3 集會把視覺和 AI 接到這個安全關卡：加入 USB 相機 snap（`ros2-usb-cam`）和邊緣 AI 感知 snap（`ai-vision-ros2`），示範執行期替換視覺模型，同時控制發布風險。

### 出處

- 原文：[Ubuntu for robotics demo part 2: how to manage robot fleets and updates on Ubuntu](https://ubuntu.com/blog/ubuntu-for-robotics-demo-part-2-how-to-manage-robot-fleets-and-updates-on-ubuntu)（Florian Nebout，Ubuntu Blog，2026 年 12 月 17 日）
- 原文提到的延伸資料：[YouTube 示範影片（第 2 集）](https://www.youtube.com/watch?v=qrtfg2lep4Y)、[用 Landscape 管理 ROS 2 系統](https://www.youtube.com/watch?v=N_rwmyksS94)、[so101-safety](https://snapcraft.io/so101-safety)、[ros2-cli](https://snapcraft.io/ros2-cli)、[snap channel 說明](https://snapcraft.io/docs/explanation/how-snaps-work/channels-and-tracks/)、[ros2-landscape-scripts](https://github.com/canonical/ros2-landscape-scripts)、[Landscape](https://ubuntu.com/landscape)
