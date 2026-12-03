---
title: Ubuntu 概念映像檔登陸 NVIDIA RTX Spark：給開發者試玩的本機 AI 環境，還不能當正式環境用
pubDate: 2026-12-03
canonicalTitle: Install Ubuntu on NVIDIA RTX Spark
canonicalUrl: https://ubuntu.com/blog/ubuntu-on-nvidia-rtx-spark
canonicalAuthor: Canonical
canonicalPubDate: 2026-12-01T09:59:16Z
sourceFeed: Ubuntu Blog
summary: Canonical 推出給開發者的 Ubuntu 概念映像檔，可以在 NVIDIA 的新款 Superchip RTX Spark（用於筆電與小型桌機）上執行 Linux。RTX Spark 搭配最高 20 核心的 Grace CPU、RTX Blackwell GPU 與最高 128 GB 統一記憶體。映像檔僅供實驗與評估，不是正式的 Ubuntu 版本；Canonical 也提供針對 RTX Spark 最佳化的 Nemotron Bolt 推論 snap。
takeaway: 這篇有兩個重點：一是 RTX Spark 的賣點是 CPU 與 GPU 共用最高 128 GB 記憶體，把模型、執行環境與周邊程序一起放進記憶體；二是 Ubuntu 的映像檔明講只是概念版本，建議保留原本的作業系統。要試之前先看已知問題清單，並備份資料。
tags:
  - AI
  - Ubuntu
---

## ikusupuroa 觀點

### 1. 先懂幾個名詞

- **NVIDIA RTX Spark**：NVIDIA 的新款 Superchip（把 CPU 與 GPU 整合在同一個封裝），用於筆電與小型桌機。
- **Grace CPU**：NVIDIA 的 Arm 架構處理器。
- **Blackwell**：NVIDIA GPU 的架構世代名稱，原文說 RTX Spark 用的是 RTX Blackwell GPU。
- **FP4**：一種低精度的數字格式，常用來衡量 AI 運算效能，原文用它說明 GPU 的最高 1 petaflop 效能。
- **unified memory**（統一記憶體）：CPU 與 GPU 共用同一塊記憶體，不用在兩者之間複製資料。
- **inference snap**：Canonical 把 AI 模型與推論執行環境一起打包成的 snap，安裝一個指令就能用。
- **concept image**（概念映像檔）：給開發者探索平台用的映像檔，不是正式發布的 Ubuntu 版本。

### 2. 值得注意的地方：記憶體決定能跑什麼

原文的論點是：記憶體決定你實際能跑什麼，但模型只是 AI 應用的一部分，執行環境、上下文和外部程序也都要同時放得下。RTX Spark 的 CPU 與 GPU 共用最高 128 GB，原文認為這樣就能把這些全部留在記憶體裡，維持高效能。

原文的規格描述是：Grace CPU 最高 20 核心、RTX Blackwell GPU 最高 1 petaflop 的 FP4 AI 效能、最高 128 GB 統一記憶體。這些數字是原文引述的最高規格，不同機型不一定相同。

另外，原文提到 RTX Spark 圍繞著和雲端相同的 Linux 加 CUDA 堆疊建置，所以在上面開發的應用，需求成長時可以擴展到其他地方。這是原文的說法，本站沒有驗證。

### 3. 這是概念映像檔，不是正式版

這一點原文講得很清楚：這個映像檔用於實驗與評估，不是可用於正式環境的 Ubuntu 版本，建議在 Ubuntu 支援成熟之前保留原本的作業系統。變更儲存空間之前要先備份資料，並依裝置廠商的指引準備復原方式。

原文另有一頁已知限制清單，裝置相容性與限制都在安裝指南裡。想試的人，先讀完那兩頁再動手比較安全。

### 4. 本機 AI 代理的起點

原文也介紹了兩個 NVIDIA 模型：

- **Nemotron Bolt**：Canonical 做成針對 RTX Spark 最佳化的推論 snap，設計給本機 AI 代理使用，支援多步推理、工具呼叫，以及瀏覽、管理檔案、操作應用程式等任務。採用 mixture-of-experts（專家混合）架構，740 億個參數裡只啟用 90 億個，在能力與推論效率之間取得平衡。
- **Nemotron 3.5 Bolt E4B 4GB**：NVIDIA 另外推出的小型模型，最低 4 GB 記憶體就能跑，可以和其他應用與模型一起執行，原文舉例是本機語音助理與互動遊戲角色。

安裝 Nemotron Bolt 的指令，原文只給了這一行：

```bash
sudo snap install nemotron-3-5-bolt
```

### 5. 還有哪些疑問

> **待確認**：原文沒有說明 RTX Spark 的上市時間，也沒有說明哪些機型或哪些廠商的產品會搭載。

> **待確認**：Nemotron Bolt 的 snap 是否只能在 RTX Spark 上執行，還是其他有 NVIDIA GPU 的 Ubuntu 機器也能安裝，原文只說「針對 RTX Spark 最佳化」。

> **待確認**：已知限制清單的內容，本站沒有確認，原文只放了連結。

## 原文精華導讀

### 重點

- Canonical 發布 Ubuntu 概念映像檔，讓開發者在 NVIDIA RTX Spark 上執行 Linux。RTX Spark 是 NVIDIA 的新款 Superchip，設計給筆電與小型桌機。
- 去年 NVIDIA DGX Spark 把大型模型實驗帶到小型桌機，當時 Ubuntu 是 DGX OS 的基礎。RTX Spark 則把本機 AI 能力帶到面向創作者、玩家與開發者的筆電與小型桌機。

### 為本機 AI 設計

- 規格：Grace CPU 最高 20 核心、RTX Blackwell GPU 最高 1 petaflop FP4 AI 效能、最高 128 GB 統一記憶體。
- 原文的論點：記憶體決定能跑什麼，但 AI 應用還需要執行環境、上下文與外部程序，128 GB 由 CPU 與 GPU 共用，可以全部放進記憶體。
- RTX Spark 圍繞著與雲端相同的 Linux 加 CUDA 堆疊建置，開發的應用可以隨需求擴展。
- 對做 AI 應用的人，意味著更多機會去研究模型如何與應用工具互動、更長的上下文怎麼影響記憶體用量、哪些任務適合在本機執行，同時縮短實驗的迭代週期。

### 熟悉的 Ubuntu 開發環境

- Ubuntu 已經把個人機器的開發與伺服器、雲端的工作接在一起；套件庫、Linux 開發工具與長期的 Arm 支援，是新硬體上的熟悉起點。
- 概念映像檔讓早期採用者探索在這個平台上的原生 Linux 開發，並在硬體支援演進時回饋意見。
- 已經用 Ubuntu 做 CUDA 專案的開發者，對作業系統、套件管理與 Linux 開發流程的熟悉度，能帶來順暢的體驗。

### 如何使用

1. 先把 RTX Spark 更新到最新韌體。
2. 到 RTX Spark 頁面下載 Ubuntu 概念映像檔。
3. 閱讀安裝指南，了解裝置相容性、已知限制與下載方式。
4. 透過 Ubuntu Discourse 分享使用心得。

原文的提醒：映像檔用於實驗與評估，不是可用於正式環境的 Ubuntu 版本；建議保留原本的作業系統，變更儲存空間之前先備份，並依裝置廠商的指引準備復原方式。

### 本機 AI 代理：Nemotron Bolt

| 項目 | 原文的說明 |
| --- | --- |
| Nemotron Bolt | 針對 RTX Spark 最佳化的推論 snap，模型與推論執行環境一起打包；支援多步推理、工具呼叫，以及瀏覽、管理檔案、操作應用程式；740 億個參數中啟用 90 億個 |
| Nemotron 3.5 Bolt E4B 4GB | NVIDIA 另外推出，最低 4 GB 記憶體即可執行自然對話與多輪代理能力，可以和其他應用一起跑，例如本機語音助理、互動遊戲角色 |

### 延伸資源

- Canonical 與 NVIDIA 的合作、inference snaps 的介紹，原文都附了連結。

### 出處

- 原文：[Install Ubuntu on NVIDIA RTX Spark](https://ubuntu.com/blog/ubuntu-on-nvidia-rtx-spark)（Canonical，Ubuntu Blog，2026 年 12 月 1 日）
- 原文提到的延伸閱讀：[RTX Spark 安裝指南](https://ubuntu.com/docs/nvidia-workstation/how-to/rtx-spark/)、[已知問題](https://ubuntu.com/docs/nvidia-workstation/reference/rtx-spark-known-issues/)、[Nemotron-3.5-Bolt-E4B-4GB](https://research.nvidia.com/labs/nemotron/Nemotron-3.5-Bolt-E4B-4GB/)、[inference snaps](https://ubuntu.com/ai/inference-snaps)
