---
title: "WebRTCでビデオ通話を試作/検証した"
emoji: "📶"
type: "tech"
topics: ["webrtc", "ios", "swift", "ipv6", "ネットワーク"]
published: false
---

## きっかけ

- 1対1のビデオ通話をゼロから作り、個人でも運営できるくらいの費用に収まるか確かめたかった。
- IPv6で端末同士が直接つながれば、映像と音声の中継費を抑えられそうだと思った。
- AIと一緒にコードを書ける今なら、iPhoneアプリを作り、AWSにサーバーを用意して、手元のiPhoneで試すところまでできそうだと思った。

iPhone同士をモバイル回線でつなぎ、IPv4とIPv6の両方で、TURNによる中継なしでビデオ通話できることを確認した。

月50万人が1人あたり月20分使うと仮定して費用も試算した。通話の準備に使うサーバーの費用を含めて、直接通話のみなら月約1.4万円、通話時間の10%を中継するなら月約6.2万円だった。

検証したのは通話経路と費用。本番向けのユーザー認証や不正利用対策などは、設計・検証ともに対象外で、試算にも含めていない。

数字から読むなら、[モバイル回線同士の実測](#モバイル回線同士)と[月額の試算](#インフラコスト)へ。

## 試作した検証環境

### 構成図

両端末はAWSのサーバーを通して、通話の準備に必要な情報を交換する。この交換をシグナリングと呼ぶ。端末同士が直接つながると、映像と音声は図の太線の経路で相手に届く。

```mermaid
flowchart TB
    A["iPhoneアプリ"] <==>|映像・音声を直接送受信| B["相手のiPhone／ブラウザ"]
    subgraph AWS["AWS"]
        CF["CloudFront<br/>ブラウザ版の配信・WSSの接続先"]
        EC["EC2（東京）<br/>シグナリングサーバー"]
    end
    A <-->|WSS| CF
    B <-->|WSS| CF
    CF <-->|WebSocketを中継| EC
```

各端末はCloudFrontにWSS（暗号化されたWebSocket）で接続する。CloudFrontはWebSocket接続を、VPCオリジン経由で東京のEC2に転送する。ブラウザ版も同じCloudFrontのドメインから開ける。

### 各アプリは何を担当する？

| 動かす場所 | 実装 | 担当すること |
| --- | --- | --- |
| iPhone | SwiftUI ＋ WebRTC Native SDK | 映像と音声を送受信し、WebRTCの接続経路と通信量を計測する |
| ブラウザ | HTML・JavaScript ＋ ブラウザ標準のWebRTC | iPhoneと同じルームに参加して、ブラウザから通話する |
| EC2 | Node.js・TypeScript ＋ WebSocketライブラリ `ws` | ブラウザ版を配信し、同じルームにいる端末間で通話の準備に必要な情報を取り次ぐ |

GitHubのREADMEに、iPhoneとブラウザで試す手順を載せた。[ローカルで動かす](https://github.com/HikaruSato/VideoChatPoC#ローカルで動かす)

### 通話の準備で使う仕組み

- WebSocketでは、端末とサーバーのどちらからでも、接続を開いたままメッセージを送れる。このPoCでは、各端末が使える映像・音声の形式と、送り先の候補を相手に伝えるために使う。URLが `ws://` なら平文で通信し、`wss://` ならTLSで暗号化する。
- STUN（スタン）を使うと、端末は外から見た自分のIPアドレスとポート番号を調べられる。このPoCでは、CloudflareのSTUNサーバーに問い合わせる。[STUNの仕様](https://www.rfc-editor.org/rfc/rfc8489.html#section-6.3)
- TURN（ターン）では、中継サーバーからIPアドレスとポートを借り、そのサーバーを経由して映像と音声を届ける。P2P Onlyでは端末同士が直接つながる経路だけを試す。P2P＋TURNでは中継経路も候補に入る。[TURNの仕様](https://www.rfc-editor.org/rfc/rfc8656.html#section-2)

:::details シグナリングの流れとOffer／Answerの転送
```mermaid
sequenceDiagram
    participant A as iPhone A
    participant S as AWSのサーバー
    participant B as iPhone B
    A->>S: ルームに参加
    B->>S: 同じルームに参加
    S-->>A: 2人揃った。提案を開始
    S-->>B: 相手の提案を待つ
    A->>S: 通話形式を提案
    S->>B: 提案を転送
    B->>S: 使える形式を返答
    S->>A: 返答を転送
```

次の図では、iPhone Aが使える映像と音声の圧縮方式を提案し、iPhone Bが応答する。

```mermaid
sequenceDiagram
    participant A as iPhone A
    participant S as EC2
    participant B as iPhone B
    A->>S: 同じルームIDで参加（join）
    B->>S: 同じルームIDで参加（join）
    S-->>A: 発信側を担当（ready）
    S-->>B: 応答側を担当（ready）
    A->>S: OfferのSDP<br/>映像はH.264かVP8、音声はOpus
    S->>B: AのOfferを届ける
    B->>S: AnswerのSDP<br/>映像はH.264、音声はOpus
    S->>A: BのAnswerを届ける
```

- 映像の圧縮方式はH.264とVP8、音声の圧縮方式はOpusを例にした。こうした通話条件はSDPという形式で記述する。Aの提案がOffer、Bの応答がAnswerだ。
- このPoCでは先にルームに入った端末がOfferを作り、EC2が同じルームの相手に届ける。
- 端末は映像・音声の形式をやり取りしながら、送り先の候補を見つけるたびに同じWebSocketで相手に送る。[WebRTC公式の接続手順](https://webrtc.org/getting-started/peer-connections)

サーバーは、送信元のWebSocket接続（`socket`）をキーに、その端末が参加しているルームを探す。同じルームにあるもう一方の接続が転送先の `peer` だ。

```ts
const room = memberships.get(socket);
if (!room) return error(socket, 'not_joined');

const peer = room.peers.find((member) => member !== socket);
if (!peer) return error(socket, 'peer_not_ready');

if (message.type === 'offer' || message.type === 'answer') {
  send(peer, { type: message.type, sdp: message.sdp });
}
```

この例では転送処理を抜き出した。サーバーはAのOfferをBに、BのAnswerをAに届ける。送る内容はメッセージの種別とSDPだ。実装では、発信側のOfferが先に届き、そのあとで応答側のAnswerが届くことも確認している。

- [同じルームの相手を探して転送する処理（server.ts）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/signaling/src/server.ts#L165)
- [iPhoneが受け取った提案・返答・候補の処理（CallModel.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/CallModel.swift#L191)
- [WebSocketで送受信するJSONの定義（Signaling.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/Signaling.swift#L149)
- [WebRTC SDKを呼び出す提案・返答の生成（MediaPeer.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/MediaPeer.swift#L266)
:::

:::details STUNで送り先を調べ、ICE候補を相手に渡す流れ
たとえば自宅のiPhoneのIPアドレスが `192.168.x.x` の場合、外に送るパケットの送信元IPアドレスやポート番号をルーターが書き換える。この仕組みをNATと呼ぶ。外にいる相手に送り先を知らせるには、まずSTUNで外から見たIPアドレスとポートを調べる。

```mermaid
sequenceDiagram
    participant A as iPhone A
    participant T as STUNサーバー
    A->>T: 私の送り先はどう見える？
    T-->>A: このIPとポートから届いたよ
```

各端末はSTUNサーバーに問い合わせ、分かったIPアドレスとポートを相手に伝える。次の図では、Aが自宅のWi-Fi、Bが別の回線にいて、候補1組で通信できた場合を示す。

```mermaid
sequenceDiagram
    participant A as iPhone A
    participant T as STUN
    participant S as EC2
    participant B as iPhone B
    A->>T: 外から見えるIPとポートを問い合わせ
    T-->>A: 外から見えたAのIPとポートを返す
    A->>S: そのIPとポートをAの候補として送る
    S->>B: Aの候補を届ける
    B->>S: B側のIPとポートの候補を送る
    S->>A: Bの候補を届ける
    A->>B: Bの候補に確認パケットを送る
    B-->>A: 受け取ったことを返す
    B->>A: Aの候補にも確認パケットを送る
    A-->>B: 受け取ったことを返す
    A->>B: 選んだ経路で映像・音声を送る
    B->>A: 同じ経路で映像・音声を送る
```

図でAがBに伝えたIPアドレスとポートは、STUNサーバーから見えた値だ。ICEではこの種類の候補を `srflx` と呼ぶ。[ICE候補の種類](#ice候補の種類)

Aは見つけたICE候補を `candidate` メッセージでEC2に送る。サーバーは候補の形式を確認し、OfferやAnswerと同じように、同じルームの相手（`peer`）へ転送する。

```ts
case 'candidate': {
  const candidate = candidateFrom(message);
  if (!candidate) return error(socket, 'invalid_candidate');
  send(peer, { type: 'candidate', ...candidate });
  return;
}
```

Bは相手のSDPを設定したあとに候補を受け取れば、すぐにWebRTCへ登録する。設定前に届いた候補は `remoteCandidates` に保持し、OfferやAnswerを設定した直後にまとめて登録する。

```swift
if peer.hasRemoteDescription {
    try await peer.addCandidate(candidate)
} else {
    guard current.remoteCandidates.count < 512 else { throw CallError("invalid_candidate") }
    current.remoteCandidates.append(candidate)
}
```

Swift側の `peer.addCandidate` がWebRTC SDKを呼び出す。WebRTCは登録された候補にパケットを送り、通信できるかを確かめる。

- [EC2で候補を受け取り、相手へ転送する（server.ts）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/signaling/src/server.ts#L185)
- [iPhoneで候補を受け取り、SDPが揃ったら登録する（CallModel.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/CallModel.swift#L211)
- [WebRTC SDKへ候補を渡す（MediaPeer.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/MediaPeer.swift#L289)
:::

:::details ルームに入れても映像が映らない場合と、TURN中継の流れ
同じルームに入れた時点では、両端末がそれぞれAWSのサーバーと通信できたことが分かる。端末同士が直接通信できるかは、回線の条件にもよる。

- 会社や施設のWi-Fiでは、WebページやWSSが使えても、相手端末に直接送るUDPパケットがファイアウォールで遮断されることがある。IPv6でも、ファイアウォールの設定によっては直接通信が止まる。
- ルーターや携帯回線のNATが、パケットの宛先ごとに外側のポートを変えることがある。STUNへの問い合わせで外から見えたポートが「ポートA」でも、相手端末との通信では「ポートB」になる場合がある。このとき、相手がポートAに送ったパケットは届かないことがある。

ICEで直接つながる経路が見つからない場合、TURNサーバーを経由できれば通話は成立する。図では、iPhone AがTURNサーバーから中継用のIPアドレスとポートを借りて通話する。[TURNが必要になるネットワークの例](https://www.rfc-editor.org/rfc/rfc8656.html#section-1)

```mermaid
sequenceDiagram
    participant A as iPhone A
    participant T as TURNサーバー
    participant B as iPhone B
    A->>T: 中継用の送り先を借りる
    T-->>A: IPアドレスとポートを割り当てる
    Note over A,B: Aはシグナリング経由でBに中継先を知らせる
    B->>T: 中継先に映像・音声を送る
    T->>A: Bの映像・音声を届ける
    A->>T: B宛てに映像・音声を送る
    T->>B: Aの映像・音声を届ける
```
:::

## 検証した組み合わせ

iPhone同士で、モバイル回線同士、同じWi-Fi、モバイル回線 × Wi-Fiを試した。どの組み合わせでも、直接通話だけを試すP2P Onlyを使った。

WebRTCが通話に使った両端の候補を「選択ペア」と呼ぶ。どちらかが中継用の候補（`relay`）ならTURN経由で、両方とも直接通信の候補ならP2Pと判定できる。IPv4かIPv6かは、両端のIPアドレスを見て判定した。

IPv4とIPv6はIPアドレスの形式で、UDPはデータを送る通信方式の一つ。「IPv4/UDP」とあれば、IPv4の宛先にUDPで送ったことを示す。

接続時間は、各端末が「2人がルームに揃った」と通知を受けてから、WebRTCが通話相手との接続を初めて報告するまでを測った。

### ICE候補の種類

ICE候補は、WebRTCが送り先として試すIPアドレスとポートの組だ。候補の種類を見ると、その送り先をどう見つけたかが分かる。

- `host` は、Wi-Fiやモバイル回線で端末自身に割り当てられたIPアドレスと、通話に使うポートの組。同じWi-FiにいるiPhone同士なら、相手の `192.168.x.x` に届くか試せる。別の回線同士でも、相手のアドレスに届けば `host` のまま通話できる。
- `srflx`（server reflexive）は、STUNサーバーなどから分かる、外から見た自分のIPアドレスとポート。iPhoneが自宅のルーターを経由してSTUNに問い合わせると、外から見えた送信元のIPアドレスとポートが返る。相手はその宛先にパケットを送って、直接届くか試す。
- `prflx`（peer reflexive）は、相手端末とパケットをやり取りして通信できるか確かめる途中で見つかる。たとえばBがAから受け取った確認パケットの送信元が、事前に聞いていたどの候補とも違う場合、BはそのIPアドレスとポートをAの新しい候補にする。
- `relay` は、TURNサーバーから借りた中継用のIPアドレスとポートだ。通話に使う候補に `relay` が含まれていれば、相手がTURNサーバーに送ったデータを、TURNサーバーが端末に届ける。

[ICEの候補種別の定義（RFC 8445）](https://www.rfc-editor.org/rfc/rfc8445.html#section-3)・[疎通確認で相手の候補を見つける手順](https://www.rfc-editor.org/rfc/rfc8445.html#section-7.3.1.3)

### モバイル回線同士

両端末のWi-Fiをオフにして試した。表に載せたのは、モバイル回線同士で直接通話できた3件を発信側のiPhoneで観測した結果だ。IPv4とIPv6のどちらでも直接通話できた例がある。

| 発信側の記録 | IPv6で接続 | IPv4で接続 | IPの種類は不明 |
| --- | --- | --- | --- |
| 自分側の候補 | `host`（端末自身のアドレス）・IPv6 | `srflx`（STUNから見えたアドレス）・IPv4 | `host`（端末自身のアドレス）・IPv6 |
| 相手側の候補 | `host`（端末自身のアドレス）・IPv6 | `srflx`（STUNから見えたアドレス）・IPv4 | `prflx`（相手との通信で見つけたアドレス）・IPの種類は不明 |
| 選ばれた経路 | P2P・UDP | P2P・UDP | P2P・UDP |
| 接続確立まで | 1.028秒 | 0.690秒 | 0.938秒 |
| 通話時間 | 40.719秒 | 29.452秒 | 22.805秒 |

IPv6で直接つながった通話では、発信側のiPhoneが6,207,295バイトを送り、8,633,203バイトを受け取った。表の右端でも直接通話できた。相手側のIPアドレスを取得できず、IPv4かIPv6かは不明だった。

### 同じWi-Fiと、モバイル回線 × Wi-Fi

iPhone 16eとiPhone SE3（第3世代）を同じWi-Fiにつないで一度通話し、片方だけをモバイル回線に切り替えてもう一度かけた。

| 実測した項目 | 同じWi-Fi | モバイル × Wi-Fi |
| --- | ---: | ---: |
| iPhone 16eの接続時間 | 1.207秒 | 0.864秒 |
| iPhone SE3の接続時間 | 0.974秒 | 0.883秒 |
| 通話時間 | 約6.9秒 | 約30秒 |
| 選ばれた候補（自分 ↔ 相手） | 双方 `host`（端末自身のアドレス） | 双方 `host`（端末自身のアドレス） |
| 最終ペアの通信方式 | IPv4/UDP | IPv4/UDP |

- どの回線を使ったかは、端末で切り替えたときに記録した。表は各条件で1通話ずつの実測値だ。
- 同じ通話について2台分の記録を照らし合わせ、最後に確認した候補の組を載せた。

![検証モード「A · P2P Only」を選んだiPhoneアプリの接続画面](/images/webrtc-p2p-iphone/ios-setup-redacted.png =360x)
*実機検証に使ったiPhoneアプリの接続画面。サーバーのURLはマスク済み。*

:::details 実際に選ばれた経路をWebRTCの統計とSwiftで確かめる
iPhone側では、`RTCPeerConnection.statistics` でWebRTCの統計を取得する。通信経路の情報を持つ `transport` から `selectedCandidatePairId` を読み、そのIDに一致する候補ペアを探す。ペアに入っている自分側と相手側の候補IDを使えば、両端の候補を取得できる。[WebRTC統計仕様の選択ペアの項目](https://www.w3.org/TR/webrtc-stats/#dom-rtctransportstats-selectedcandidatepairid)

```swift
let selectedIDs = Set(transports.values.compactMap { $0.text("selectedCandidatePairId") })
let allSelected = transports.values.allSatisfy { $0.text("selectedCandidatePairId") != nil }
let pair: Stat? = allSelected && selectedIDs.count == 1 ? selectedIDs.first.flatMap { stats[$0] } : nil
var metrics = CallMetrics()
if let pair, pair.type == "candidate-pair", let id = selectedIDs.first {
    let local = pair.text("localCandidateId").flatMap { stats[$0] }
    let remote = pair.text("remoteCandidateId").flatMap { stats[$0] }
    metrics.pair = CandidatePair(
        id: id,
        local: CandidateMetric(stat: local?.type == "local-candidate" ? local : nil),
        remote: CandidateMetric(stat: remote?.type == "remote-candidate" ? remote : nil)
    )
}
```

この抜粋では、調べたすべての `transport` から同じ候補ペアのIDが取れたときに、その1組を結果に入れる。

- P2PかTURN経由かは、両端の候補の種類で判定する。片側でも `relay` ならTURN経由になる。両側とも `host`、`srflx`、`prflx` のいずれかならP2Pだ。
- 両端のIPアドレスがIPv4ならIPv4、両方がIPv6ならIPv6と判定する。片側のアドレスを取得できない場合は「不明」とする。

```swift
var route: RouteKind? {
    if local.type == "relay" || remote.type == "relay" { return .relay }
    if local.type != nil && remote.type != nil { return .p2p }
    return nil
}

var familyLabel: String {
    guard let local = local.family, let remote = remote.family else { return "不明" }
    return local == remote ? local.label : "混在"
}
```

- [iPhoneでWebRTCの統計を取得する（MediaPeer.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/MediaPeer.swift#L298)
- [選択された候補ペアと両端の候補を取得する（Stats.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/Core/Stats.swift#L159)
- [候補のIPアドレスと種別から経路を判定する（Stats.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/Core/Stats.swift#L38)
:::

## インフラコスト

国内で月50万人が利用し、1人あたり月20分の1対1通話をすると仮定した。この条件で、P2P OnlyとP2P＋TURNの月額を比べた。サービス全体でどれくらい中継が必要かは測っていないため、P2P＋TURNでは通話時間の10%を中継すると仮定した。

公開単価をもとに税別で試算し、円換算には1ドル＝150円を使った。

| 月額（税別） | P2P Only | P2P＋TURN（中継率10%） |
| --- | ---: | ---: |
| シグナリング・運用費 | $90.80（13,620円） | $90.80（13,620円） |
| メディア中継費 | $0（0円） | $325（48,750円） |
| 合計 | $90.80（13,620円） | $415.80（62,370円） |

中継費は、中継した時間と転送量で変わる。長い通話に中継が偏ると、件数で数えた中継率より、通話時間で数えた中継率のほうが高くなる。

### 今回の検証構成を拡張した場合のシグナリング費用

実機検証ではEC2を1台使った。この構成をもとに、試算では同時に接続する端末の数からEC2の台数を見積もった。

利用者全員の利用時間を足すと、同じ通話が両端で数えられる。通話時間はその合計を半分にして求めた。計算は `50万人 × 20分 ÷ 2人 = 延べ500万分`。1通話を平均10分とすると、月50万通話になる。各端末が通話中だけWSS接続を1本維持する場合、再試行を除くと月100万接続になる。

平均の同時接続数は約228端末。全端末の接続時間1,000万分を、月730時間にあたる43,800分で割って求めた。ピークは平均の3倍で約685端末、EC2の1台あたり150端末を想定し、5台分の費用を見込んだ。

| 毎月のシグナリング費用 | 計算の前提 | 月額 |
| --- | --- | ---: |
| 検証構成をベースにしたEC2＋EBS | t4g.smallを730時間、gp3を8 GBずつ、計5台 | $82.68（12,402円） |
| CloudFrontのWSS接続開始 | 日本のエッジで100万回 × $0.012/1万回 | $1.20（180円） |
| CloudFrontからシグナリングサーバーへの転送 | SDP・ICE等の上りを月32 GBと仮定 × $0.06/GB | $1.92（288円） |
| 運用予備費 | 保存と監視の予算枠 | $5.00（750円） |
| 合計 | | $90.80（13,620円） |

EC2＋EBSの計算式は `5 × (730 × $0.0216 + 8 × $0.096)`。CloudFrontでは、WSSの接続開始をプロキシリクエストとして数え、EC2への転送とあわせて費用を計上した。端末に返すデータも月32 GBとし、従量制CloudFrontの月1 TBの下り無料枠を使えると仮定した。[EC2・EBSの東京単価（CSV）](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/20261201195509/ap-northeast-1/index.csv)・[CloudFrontの単価（CSV）](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonCloudFront/current/index.csv)・[WebSocketの課金区分](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/billing-and-usage-interpreting.html)・[無料枠の対象](https://aws.amazon.com/jp/cloudfront/faqs/)

試算では、端末がルームIDに応じて接続するEC2を選ぶ構成を想定した。待機や再接続を含めたピーク時の負荷や、障害時に接続を引き継げるかは確認していない。

### 中継が増えると月額はどう変わるか

実測欄の送受信バイト数は、直接通話の1件で発信側のiPhoneが記録した値だ。費用を試算するため、Cloudflare Realtime TURNが両端末に送る課金対象データは、1通話あたり合計で平均2 Mbpsと別途仮定した。中継1分あたり15 MBにあたる。

月500万分の10%を中継すると、転送量は7,500 GBになる。同社の映像配信サービスと共有する無料枠1,000 GBをすべて使えるなら、TURN費は `(7,500 − 1,000) × $0.05 = $325`。[TURNの課金対象と単価](https://developers.cloudflare.com/realtime/turn/faq/)・[共有無料枠](https://developers.cloudflare.com/realtime/sfu/platform/pricing/)

同じ条件で通話時間の30%を中継すると、シグナリング費用を含めて月$1,165.80（174,870円）になる。すべての通話を中継すると月$3,790.80（568,620円）になる。

## まとめ（わかったこと）

- 直接通話では映像と音声の中継費を省ける。シグナリングサーバーの運用などには費用がかかる。月50万人が1人あたり月20分使うと仮定した試算では、直接通話のみで月約1.4万円、通話時間の10%を中継すると月約6.2万円だった。
- モバイル回線同士で、IPv6/UDPとIPv4/UDPの両方で直接通話できた。どの利用者同士でも直接つながるなら、TURNは要らない。IPv6が使える端末同士でも、ファイアウォールなどが直接通信を遮ることはある。IPv6の有無で直接接続の成功率がどう変わるかを知るには、端末と回線の条件をそろえて比べる必要がある。

検証に使ったiPhoneアプリとシグナリングサーバーのコード、セットアップ手順はGitHubにまとめた。[VideoChatPoC（GitHub）](https://github.com/HikaruSato/VideoChatPoC)
