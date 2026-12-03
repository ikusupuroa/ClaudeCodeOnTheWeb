---
title: 用 core26 打包 ROS 2 Lyrical 機器人應用：Snapcraft 9.1 新增 ros2-lyrical 擴充、內容共享 snap 已上架
pubDate: 2026-12-03
canonicalTitle: Snap your robot’s ROS 2 Lyrical apps on core26
canonicalUrl: https://canonical.com/blog/snap-your-robots-ros-2-lyrical-apps-on-core26
canonicalAuthor: Florencia Cabral Berenfus
canonicalPubDate: 2026-12-02T18:44:11Z
sourceFeed: Canonical Blog
summary: ROS 2 的新長期支援版 Lyrical Luth 以 Ubuntu 26.04 LTS 為基礎，Ubuntu Core 26 也已推出。原文說明 core26 對機器人 snap 的改變（最長 15 年安全維護、更小的基礎 snap 更新、Chisel 建置的基礎、元件正式可用、arm64 的 Livepatch），介紹內容共享的 ROS 2 Lyrical snap，並用兩個 snapcraft.yaml 範例示範如何打包：內含 ROS 2 執行環境，或改用內容共享。
takeaway: 這篇給機器人團隊的訊息很直接：新的 LTS 世代是把整支機隊往前搬的自然時間點。Snap 把應用和相依套件一起打包，再加上嚴格隔離與交易式更新，所以更像機器人的部署基礎設施，而不只是打包格式。範例顯示，從 Jazzy 搬到 Lyrical，設定檔只差四個詞。本站沒有實際建置過這些範例。
tags:
  - Robotics
  - Ubuntu
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **ROS 2**（Robot Operating System 2）：機器人軟體的開源框架。本站的〈[機器人資料不再漏錄：用 ros2-exporter-agent 自動錄製並上傳 ROS 2 bag](../ros2-bag-auto-recording-upload/)〉用過它。
- **Lyrical Luth、Jazzy**：ROS 2 的版本代號。Lyrical 是新的長期支援（LTS）版，Jazzy 是前一個對應 Ubuntu 24.04 的版本。
- **snap**：把應用程式與相依套件一起打包的格式，有嚴格隔離（strict confinement）與交易式更新。
- **base snap**（基礎 snap）：每個 snap 都要宣告的最小根檔案系統，提供共用函式庫與執行環境。core26 就是以 Ubuntu 26.04 LTS 建置的最新基礎，core24 對應 24.04，core22 對應 22.04。
- **Ubuntu Core**：完全以 snap 組成、不可變（immutable）的 Ubuntu，用於嵌入式裝置。Ubuntu Core 26 以 core26 為基礎。
- **Snapcraft**：打包 snap 的工具，設定寫在 `snapcraft.yaml`。
- **content sharing**（內容共享）：讓同一台機器人上的多個 snap，共用一份來自基礎 snap 的 ROS 2，不必各自內含一份。
- **ESM for ROS**：Canonical 的 ROS 延伸安全維護服務。
- **Chisel**：Canonical 用來切出最小化根檔案系統的工具，能追蹤每個檔案來自哪個套件。

### 2. 值得注意的地方：機隊的平台壽命

原文開頭的說法是，機器人機隊出貨的平台往往要用好幾年，所以新的 LTS 世代是把機隊往前搬的自然時間點。它列出的時間表是：ROS 2 Lyrical 再有五年支援，加上透過 ESM for ROS 再多 10 年，Ubuntu Core 26 則最長提供 15 年的安全維護。原文也提到，Lyrical 本身會在 2031 年 5 月結束支援，所以這 15 年超過 Lyrical 的生命週期。

對學習者來說，這篇其實把「為什麼用 snap」說得很清楚：snap 是一整套部署基礎設施，包含打包、嚴格隔離、交易式更新，而且 base snap 讓應用在不同的 Linux 發行版上都用同一個 Ubuntu 26.04 環境執行。

### 3. core26 對機器人 snap 帶來什麼

原文列了五項：

| 改進 | 原文的說明 |
| --- | --- |
| 長期安全維護 | 最長 15 年，超過 Lyrical 的 2031 年 5 月結束日 |
| 更小的基礎 snap 更新 | 改良的 snap-delta 格式讓 core 基礎 snap 的更新從 16MB 降到 1.5MB，節省頻寬 |
| Chisel 建置的基礎 | 基礎映像檔縮小 7%，每個檔案都追溯到來源套件，讓完整性檢查與弱點分流更精確，也支援歐盟 CRA 合規 |
| 元件正式可用 | 大型或可選的資源（驅動程式、翻譯、除錯符號）可以和 snap 一起打包，只安裝在需要的裝置上 |
| arm64 的 Livepatch | 重大與高優先的 kernel 修補不用重新開機，現在也支援 arm64 裝置 |

要注意的一項改變：core26 的基礎 snap 不再內含 Python 執行環境，但 Snapcraft 會自動把直譯器和需要它的 ROS 2 應用一起放進去。其他變動見原文提到的 core24 到 core26 遷移指南。

### 4. 兩種打包方式

Snapcraft 9.1 帶來 ros2-lyrical 擴充，而且 ROS 2 Lyrical 的內容共享 snap 已經在 Snap Store 上架。原文用同一個範例（ROS 2 demos 的 talker 與 listener）示範兩種做法：

- **內含執行環境**：設定 `extensions: [ros2-lyrical]`，並用 `stage-packages` 把 ROS 2 放進 snap。和 Jazzy 的版本比，差異只有四個詞：base、擴充名稱，以及 `stage-packages` 與指令路徑裡的版本代號。
- **內容共享**：改用 `extensions: [ros2-lyrical-ros-base]`，並拿掉 ROS 2 的 `stage-packages`，執行環境由內容 snap 在執行時供應，snapd 會一併安裝。

內容共享的好處，原文的說法是應用 snap 不再各自內含一份 ROS 2，所以 snap 更小、建置更快，也能省下裝置的磁碟空間與更新頻寬。選擇 snap 時，原文建議挑最小、能滿足相依關係的版本：`ros-core` 給只需要客戶端函式庫與 launch 的無頭節點，`ros-base` 是機器人的一般選擇，另外有包含 rviz2、rqt 與 demo 的桌面版，適合開發工作站或有操作員顯示器的機器人。

這兩個範例，本站沒有實際建置過。

### 5. 還有哪些疑問

> **待確認**：原文說 core26 與 Ubuntu Core 26 最長 15 年安全維護，但沒有說明需要什麼訂閱條件，以及 ESM for ROS 的 10 年與它之間的關係。

> **待確認**：原文只說 core24 到 core26 有「其他變動」，詳細內容在遷移指南，本站沒有查證，既有機隊升級時要看過那份指南。

> **待確認**：原文沒有說明 Ubuntu Core 26 現有機器上，從 core24 的 snap 搬到 core26 的更新方式與相容性。

## 原文精華導讀

### 重點

- ROS 2 LTS Lyrical Luth（以 Ubuntu 26.04 LTS 為基礎）與 Ubuntu Core 26 現在都可以用在機器人上。
- 機器人機隊的平台往往待很多年，新的 LTS 世代是把機隊往前搬的自然時間點。Lyrical 再有五年支援，透過 ESM for ROS 再多 10 年，都可以現在開始打包。
- 原文分三部分：平台（core26 對機器人 snap 的改變）、執行環境（ROS 2 Lyrical 內容共享 snap，怎麼選）、打包（在 core26 上打包 Lyrical 應用，內含或內容共享）。

### 什麼是 core26

- 每個 snap 都要宣告一個 base，也就是提供共用函式庫與執行環境的最小根檔案系統。core26 是最新的基礎 snap，以 Ubuntu 26.04 LTS 建置，就像 core24 以 24.04 建置、core22 以 22.04 建置。
- 在 `snapcraft.yaml` 設定 `base: core26`，代表 snap 在 Ubuntu 26.04 環境建置與執行，不論主機是哪個 Linux 發行版。ROS 2 Lyrical 以 Ubuntu 26.04 為目標，所以 core26 是它自然的基礎。
- core26 也是 Ubuntu Core 26 的基礎，Ubuntu Core 26 是完全以 snap 組成、不可變的嵌入式 Ubuntu 平台。

### core26 為機器人 snap 帶來什麼

- Snap 把嵌入式 Linux 應用與所有相依套件打包，並提供嚴格隔離與交易式更新，這讓 snap 是機器人的部署基礎設施，而不只是打包格式。
- Snapcraft 9.1 從建置到部署都支援新的機器人堆疊，並新增 core26 的 ros2-lyrical 擴充。ROS 2 Lyrical 內容共享 snap 已在 Snap Store 上架；Jazzy 在 core24 的做法依然適用，可以內含 ROS 2 執行環境，也可以從內容 snap 取用。
- 因為 core26 以 Ubuntu 26.04 LTS 建置，Lyrical snap 執行時用的是上游專案建置與測試的相同工具鏈。
- Ubuntu Core 26 對部署中的機器人帶來的好處：最長 15 年安全維護、更小的基礎 snap 更新（16MB 降到 1.5MB）、Chisel 建置的基礎（縮小 7%、可追溯、利於 CRA 合規）、元件正式可用、arm64 的 Livepatch。
- 一項變動：core26 基礎 snap 不再含 Python 執行環境，Snapcraft 會把直譯器和需要它的 ROS 2 應用一起放進去。

### ROS 2 Lyrical 內容共享 snap

- 內容共享讓同一台機器人上的多個 snap，共用來自基礎 snap 的一份 ROS 2；每個應用 snap 不再內含自己的 ROS 2，因此更小、建置更快，並節省磁碟空間與更新頻寬。
- Ubuntu Robotics Community 發布 ROS 2 Lyrical 的基礎 snap：ros-core、ros-base、ros-desktop，各有一個「-dev」版。都是嚴格隔離、建置在 core26、提供 amd64 與 arm64，位於 latest/stable。
- 選擇原則：挑最小、能滿足相依樹的版本。ros-core 用於只需要客戶端函式庫與 launch 的無頭節點；ros-base 是機器人的一般選擇，加上 tf2、urdf、rosbag2；桌面版再加上 rviz2、rqt 與 demo，適合開發工作站或有操作員顯示器的機器人。
- 和 Humble、Jazzy 的版本一樣，每個 Lyrical 版本都內含 rmw_zenoh_cpp；內容共享 snap 也能用，只要在應用環境設定 `RMW_IMPLEMENTATION: rmw_zenoh_cpp`，不用額外安裝 RMW 套件。

### 範例一：內含 ROS 2 Lyrical 執行環境

原文的 `source_pkg_lyrical_core26` 範例，從原始碼建置 ROS 2 套件，並把 Lyrical 執行環境放進 snap。設定檔的重點如下：

```yaml
base: core26
parts:
  ros-demos:
    plugin: colcon
    source: https://github.com/ros2/demos.git
    source-branch: lyrical
    source-subdir: demo_nodes_cpp
    stage-packages: [ros-lyrical-ros2launch]
apps:
  ros2-lyrical-talker-listener:
    command: ros2 launch demo_nodes_cpp talker_listener_launch.py
    plugs: [network, network-bind]
    extensions: [ros2-lyrical]
```

`ros2-lyrical` 擴充會設定 snap 內的 Lyrical 建置與執行環境。與 Jazzy 的相同範例相比，差異只有四個詞：base、擴充名稱，以及 `stage-packages` 與指令路徑裡的發行版名稱。

### 範例二：從內容 snap 取用 ROS 2 Lyrical

內容共享時，擴充換掉，ROS 2 的 `stage-packages` 拿掉：

```yaml
base: core26
parts:
  ros-demos:
    plugin: colcon
    source: https://github.com/ros2/demos.git
    source-branch: lyrical
    source-subdir: demo_nodes_cpp
apps:
  ros2-lyrical-cs-talker-listener:
    command: ros2 launch demo_nodes_cpp talker_listener_launch.py
    plugs: [network, network-bind]
    extensions: [ros2-lyrical-ros-base]
```

與內含版本相比，擴充不同、ROS 2 的 `stage-packages` 消失；那一層由內容 snap 在執行時供應，snapd 會和應用一起安裝。

### 開始使用的資源

- 想從零學起：「From zero to hero」系列，從第一個 hello-world snap 到 TurtleBot3 機器人的自訂 Ubuntu Core 映像檔。
- 專案範本：Get started with ROS 2 snaps；平台介紹：Ubuntu Core overview。
- 想立刻試：建置 `source_pkg_lyrical_core26` 範例；準備開始打包，可看 ROS 2 內容擴充文件。
- 既有的 core24 snap：照 core24 到 core26 遷移指南處理。

原文的結論：Lyrical 與 Ubuntu Core 26 設下未來 15 年機器人的基準；不論 ROS 2 堆疊是單一 snap 還是多個共用執行環境的 snap，現在都能在 core26 上建置與執行。

### 出處

- 原文：[Snap your robot’s ROS 2 Lyrical apps on core26](https://canonical.com/blog/snap-your-robots-ros-2-lyrical-apps-on-core26)（Florencia Cabral Berenfus，Canonical Blog，2026 年 12 月 2 日）
- 原文提到的延伸閱讀：[core24 to core26 migration guide](https://ubuntu.com/docs/snapcraft/9/how-to/change-bases/change-from-core24-to-core26/)、[ROS 2 extensions](https://ubuntu.com/docs/snapcraft/9/reference/extensions/ros-2-extensions/)、[Building ROS snaps with content sharing](https://ubuntu.com/robotics/docs/en/latest/tutorials/snaps-core/building-ros-snaps-with-content-sharing/)、[source_pkg_lyrical_core26 範例](https://github.com/ubuntu-robotics/ros-snaps-examples/tree/main/source_pkg_lyrical_core26)、[ESM for ROS](https://ubuntu.com/robotics/ros-esm)
