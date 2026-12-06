---
title: "WebRTCでビデオ通話を試作/検証した"
emoji: "📶"
type: "tech"
topics: ["webrtc", "ios", "swift", "ipv6", "ネットワーク"]
published: false
---

## 経緯

1対1のビデオ通話をゼロから作ると、個人でも運営できるくらいの費用に収まるのか気になっていました。IPv6で端末同士が直接つながれば、映像と音声を中継する費用は抑えられそうです。AIと一緒にコードを書ける今なら、iPhoneアプリとAWSの環境を作って、手元の端末で確かめるところまでできそうだと思い、試作しました。

実機検証では、モバイル回線同士でTURNによる中継を使わず、IPv4とIPv6の両方でビデオ通話が成立しました。月50万人が1人あたり月20分使うと仮定した試算では、シグナリング費を含めて、直接通話のみなら月約1.4万円、通話時間の10%を中継するなら月約6.2万円でした。

今回の検証は通話経路と費用に絞りました。ユーザー認証や不正利用対策など、本番運用に向けたセキュリティの設計・検証と、それにかかる費用は対象外です。

先に数字を見たい方は、[実機の結果](#検証した組み合わせ)と[月額の試算](#インフラコスト)から読めます。

## 試作した検証環境

### 構成図

端末はAWSのサーバーを通して、通話の準備に必要な情報を交換します。この交換をシグナリングと呼びます。直接つながった通話では、図の太線のように映像と音声が端末間を流れます。

```mermaid
flowchart TB
    A["iPhoneアプリ"] <==>|映像・音声を直接送受信| B["相手のiPhone／ブラウザ"]
    subgraph AWS["AWS"]
        CF["CloudFront<br/>公開入口"]
        EC["EC2（東京）<br/>シグナリングサーバー"]
    end
    A <-->|WSS| CF
    B <-->|WSS| CF
    CF <-->|WebSocketを中継| EC
```

各端末はCloudFrontにWSS（暗号化されたWebSocket）で接続します。CloudFrontはその接続をVPCオリジン経由で東京のEC2に取り次ぎます。ブラウザ版のページも同じCloudFrontのドメインから開けます。

### 各アプリは何を担当する？

| 動かす場所 | 実装 | 担当すること |
| --- | --- | --- |
| iPhone | SwiftUI ＋ WebRTC Native SDK | 映像と音声を送受信し、WebRTCの接続経路と通信量を計測する |
| ブラウザ | HTML・JavaScript ＋ ブラウザ標準のWebRTC | iPhoneと同じルームに参加して、ブラウザから通話する |
| EC2 | Node.js・TypeScript ＋ WebSocketライブラリ `ws` | ブラウザ版を配信し、同じルームにいる端末間で通話の準備に必要な情報を取り次ぐ |

手元で動かす場合は、GitHubのREADMEにiPhoneとブラウザで試す手順があります。[ローカルで動かす](https://github.com/HikaruSato/VideoChatPoC#ローカルで動かす)

### 通話の準備で使う仕組み

- WebSocketは、端末とサーバーが接続を開いたまま、どちらからでもメッセージを送れる通信方式です。このPoCでは、対応する映像・音声の形式や、通信先の候補を相手に伝えるために使います。URLが `ws://` なら平文、`wss://` ならTLSで暗号化されたWebSocketです。
- STUN（スタン）は、端末が外のネットワークからどう見えるかを調べる仕組みです。端末がCloudflareのSTUNサーバーに問い合わせると、サーバーから見えたIPアドレスとポート番号が返ります。[STUNの仕様](https://www.rfc-editor.org/rfc/rfc8489.html#section-6.3)
- TURN（ターン）は、中継サーバー上の送り先を借り、そこを経由して映像と音声を届ける仕組みです。P2P Onlyは直接つながる経路だけを試し、P2P＋TURNは中継経路も候補に入れます。[TURNの仕様](https://www.rfc-editor.org/rfc/rfc8656.html#section-2)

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

やり取りするメッセージの中身を、映像の圧縮方式を決める例で具体化すると、次のようになります。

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

- H.264とVP8は映像、Opusは音声を圧縮する方式の例です。SDPはこうした通話条件を記述する形式で、Aの提案をOffer、Bの応答をAnswerと呼びます。
- このPoCでは先にルームに入った端末がOfferを作り、EC2が同じルームの相手に届けます。
- 映像・音声の形式をやり取りするのと並行して、通信先の候補も見つかり次第、同じWebSocketで相手に送ります。[WebRTC公式の接続手順](https://webrtc.org/getting-started/peer-connections)

サーバーは、メッセージを送ってきた端末のWebSocket接続（`socket`）から、その端末が参加しているルームを引きます。ルーム内で自分以外の接続を探すと、それが転送先の `peer` です。

```ts
const room = memberships.get(socket);
if (!room) return error(socket, 'not_joined');

const peer = room.peers.find((member) => member !== socket);
if (!peer) return error(socket, 'peer_not_ready');

if (message.type === 'offer' || message.type === 'answer') {
  send(peer, { type: message.type, sdp: message.sdp });
}
```

これは転送に絞った例です。AからOfferが来ればBの接続へ、BからAnswerが来ればAの接続へ、メッセージの種別とSDPを送ります。実装では、発信側からOfferが届き、その後に応答側からAnswerが届く順番も確認しています。

- [同じルームの相手を探して転送する処理（server.ts）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/signaling/src/server.ts#L165)
- [iPhoneが受け取った提案・返答・候補の処理（CallModel.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/CallModel.swift#L191)
- [WebSocketで送受信するJSONの定義（Signaling.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/Signaling.swift#L149)
- [WebRTC SDKを呼び出す提案・返答の生成（MediaPeer.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/MediaPeer.swift#L266)
:::

:::details STUNで送り先を調べ、ICE候補を相手に渡す流れ
たとえば自宅のiPhoneのIPアドレスが `192.168.x.x` の場合、ルーターが外への通信に使うIPアドレスやポート番号を書き換えます。この仕組みをNATと呼びます。外にいる相手に送り先を知らせるため、まずSTUNで外からどう見えるかを調べます。

```mermaid
sequenceDiagram
    participant A as iPhone A
    participant T as STUNサーバー
    A->>T: 私の送り先はどう見える？
    T-->>A: このIPとポートから届いたよ
```

各端末がこの問い合わせを行い、見つかった送り先を相手に伝えます。たとえば、Aが自宅のWi-Fi、Bが別の回線にいる場合です。図は候補1組で通信できた例に絞っています。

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

通信を試す送り先（IPアドレスとポート）のことを「ICE候補」と呼びます。ICEでは両端末の候補を組み合わせて通信を試します。実測表の「選択ペア」は、実際に使われた自分側と相手側の候補の組です。[ICEの仕様](https://www.rfc-editor.org/rfc/rfc8445.html#section-2.2)

| 送り先の見つけ方 | ICE候補の種類 |
| --- | --- |
| 端末自身のネットワーク接続に割り当てられたアドレスを使う | `host` |
| STUNに問い合わせ、外から見える送り先を知る。図のAが相手に伝えた候補がこの例 | `srflx` |
| 相手との確認パケットのやり取りで、新しい送り先を知る | `prflx` |
| TURNから中継用の送り先を借りる | `relay` |

Aが見つけたICE候補は、`candidate` メッセージでEC2に届きます。サーバーは候補の形式を確認し、OfferやAnswerと同じように、同じルームの相手（`peer`）へ転送します。

```ts
case 'candidate': {
  const candidate = candidateFrom(message);
  if (!candidate) return error(socket, 'invalid_candidate');
  send(peer, { type: 'candidate', ...candidate });
  return;
}
```

Bは受け取った候補を、相手のSDPが設定済みならすぐにWebRTCへ登録します。まだなら `remoteCandidates` に貯めて、OfferやAnswerを設定した直後にまとめて登録します。

```swift
if peer.hasRemoteDescription {
    try await peer.addCandidate(candidate)
} else {
    guard current.remoteCandidates.count < 512 else { throw CallError("invalid_candidate") }
    current.remoteCandidates.append(candidate)
}
```

Swift側の `peer.addCandidate` はWebRTC SDKを呼び出します。登録された候補を使って実際に疎通を確かめるのはWebRTCです。

- [EC2で候補を受け取り、相手へ転送する（server.ts）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/signaling/src/server.ts#L185)
- [iPhoneで候補を受け取り、SDPが揃ったら登録する（CallModel.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/CallModel.swift#L211)
- [WebRTC SDKへ候補を渡す（MediaPeer.swift）](https://github.com/HikaruSato/VideoChatPoC/blob/af3a00a23494c7e9da0bf7ae8cc2d1f9e77ee318/ios/VideoChatPoC/MediaPeer.swift#L289)
:::

:::details ルームに入れても映像が映らない場合と、TURN中継の流れ
同じルームに入れた時点で確認できるのは、両端末からAWSのサーバーに届いたことです。端末同士の通信が通らない場面には、たとえば次があります。

- 会社や施設のWi-Fiで、WebページやWSSは使えても、インターネット上の相手端末へ直接UDPを送る通信がファイアウォールで遮断される場合。IPv6でも、フィルタリングの設定によっては直接通信が止まります。
- ルーターや携帯回線のNATが送り先ごとに外側のポートを変える場合。たとえばSTUNへの問い合わせで外から見えたポートが「ポートA」でも、相手端末への通信では「ポートB」が割り当てられ、相手がポートAに送っても届かないことがあります。

ICEで直接つながる経路が見つからなくても、TURNの中継経路が使えれば通話できます。図は、iPhone Aが中継用のIPアドレスとポートを借り、その経路で通話する例です。[TURNが必要になるネットワークの例](https://www.rfc-editor.org/rfc/rfc8656.html#section-1)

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

iPhone同士で、モバイル回線同士、同じWi-Fi、モバイル回線とWi-Fiの組み合わせを試しました。全条件でP2P Onlyを使い、WebRTCが実際に通話に使った両端の通信先（選択ペア）を確認しました。

選択ペアを見れば、片側でも中継用の候補（`relay`）ならTURN経由、両端とも直接通信の候補ならP2Pと判定できます。IPv4かIPv6かは、両端のIPアドレスから確認しました。

IPv4とIPv6はIPアドレスの形式です。UDPはデータを送る通信方式の一つです。たとえば「IPv4/UDP」は、IPv4の宛先にUDPで送ったという意味です。

接続時間は、各端末が「2人がルームに揃った」と通知されてから、WebRTCが初めて「相手とつながった」と報告するまでです。

### モバイル回線同士

両端末のWi-Fiをオフにし、モバイル回線同士で直接通話できた3件を載せています。いずれも発信側のiPhoneで観測した結果で、IPv4でもIPv6でも直接通話が成立した例を確認できました。

| 発信側の記録 | IPv6で接続 | IPv4で接続 | IPの種類は不明 |
| --- | --- | --- | --- |
| 自分側の候補 | `host`（端末自身のアドレス）・IPv6 | `srflx`（STUNから見えたアドレス）・IPv4 | `host`（端末自身のアドレス）・IPv6 |
| 相手側の候補 | `host`（端末自身のアドレス）・IPv6 | `srflx`（STUNから見えたアドレス）・IPv4 | `prflx`（相手との通信で見つけたアドレス）・IPの種類は不明 |
| 選ばれた経路 | P2P・UDP | P2P・UDP | P2P・UDP |
| 接続確立まで | 1.028秒 | 0.690秒 | 0.938秒 |
| 通話時間 | 40.719秒 | 29.452秒 | 22.805秒 |

IPv6で直接つながった例では、発信側のiPhoneが6,207,295バイトを送り、8,633,203バイトを受け取りました。表の右端も直接通話です。相手側のIPアドレスを取得できなかったため、IPv4かIPv6かは不明としました。

### 同じWi-Fiと、モバイル回線 × Wi-Fi

iPhone 16eとiPhone SE3（第3世代）を同じWi-Fiにつないで一度通話し、片方だけをモバイル回線に切り替えてもう一度かけました。

| 実測した項目 | 同じWi-Fi | モバイル × Wi-Fi |
| --- | ---: | ---: |
| iPhone 16eの接続時間 | 1.207秒 | 0.864秒 |
| iPhone SE3の接続時間 | 0.974秒 | 0.883秒 |
| 通話時間 | 約6.9秒 | 約30秒 |
| 選ばれた候補（自分 ↔ 相手） | 双方 `host`（端末自身のアドレス） | 双方 `host`（端末自身のアドレス） |
| 最終ペアの通信方式 | IPv4/UDP | IPv4/UDP |

- 回線の組み合わせは手元の操作で記録しました。表は各条件での1通話ずつの実測値です。
- 表の候補は、同じ通話について2台の記録を照らし合わせ、最後に確認した組み合わせです。

![検証モード「A · P2P Only」を選んだiPhoneアプリの接続画面](/images/webrtc-p2p-iphone/ios-setup-redacted.png =360x)
*実機検証に使ったiPhoneアプリの接続画面。サーバーのURLはマスクしています。*

:::details 実際に選ばれた経路をWebRTCの統計とSwiftで確かめる
通話に使われた経路は、iPhone側で `RTCPeerConnection.statistics` を読んで確かめます。WebRTCの統計にある通信経路の情報（`transport`）から `selectedCandidatePairId` を取得し、そのIDで候補ペアを引きます。ペアには自分側と相手側それぞれの候補IDが入っているので、そこから両端の候補を取得できます。[WebRTC統計仕様の選択ペアの項目](https://www.w3.org/TR/webrtc-stats/#dom-rtctransportstats-selectedcandidatepairid)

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

この抜粋では、調べた `transport` の選択先がすべて同じペアIDを指しているときに、その1組を結果に入れています。

- P2PかTURN経由かは候補種別で判定します。片側でも `relay` ならTURN中継です。両側とも `host`、`srflx`、`prflx` のいずれかならP2Pです。
- IPv4かIPv6かは、両端の候補のIPアドレスをそれぞれ解析して判定します。両方がIPv4ならIPv4、両方がIPv6ならIPv6です。片側のアドレスを取得できない場合は「不明」にします。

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

月50万人が国内で1人あたり月20分の1対1通話を利用すると仮定し、P2P OnlyとP2P＋TURNの月額を比べました。サービス全体でどれくらい中継が必要かは未計測なので、P2P＋TURNでは通話時間の10%を中継すると仮定します。

金額は公開単価に基づく税別の試算です。円換算には1ドル＝150円を使いました。

| 月額（税別） | P2P Only | P2P＋TURN（中継率10%） |
| --- | ---: | ---: |
| シグナリング・運用費 | $90.80（13,620円） | $90.80（13,620円） |
| メディア中継費 | $0（0円） | $325（48,750円） |
| 合計 | $90.80（13,620円） | $415.80（62,370円） |

費用は中継した時間と転送量で変わります。長い通話が中継に偏ると、中継した件数の割合よりも時間の割合が大きくなります。

### 今回の検証構成を拡張した場合のシグナリング費用

実機検証ではEC2を1台使いました。ここでは同じ構成をベースに、同時に何台の端末がつながるかを見積もってサーバー台数を決めます。

1通話を平均10分として、月間の通話需要は `50万人 × 20分 ÷ 2人 = 延べ500万分`、回数にすると月50万通話です。通話中だけ各端末がWSSを1本維持し、再試行を除けば月100万接続になります。

月730時間で均すと、平均の同時接続数は約228端末（全端末の接続時間1,000万分 ÷ 43,800分）です。ピークを平均の3倍の約685端末、サーバー1台あたりの計画値を150端末と仮定して、5台分を計上しました。

| 毎月のシグナリング費用 | 計算の前提 | 月額 |
| --- | --- | ---: |
| 検証構成をベースにしたEC2＋EBS | t4g.smallを730時間、gp3を8 GBずつ、計5台 | $82.68（12,402円） |
| CloudFrontのWSS接続開始 | 日本のエッジで100万回 × $0.012/1万回 | $1.20（180円） |
| CloudFrontからシグナリングサーバーへの転送 | SDP・ICE等の上りを月32 GBと仮定 × $0.06/GB | $1.92（288円） |
| 運用予備費 | 保存と監視の予算枠 | $5.00（750円） |
| 合計 | | $90.80（13,620円） |

EC2＋EBSは `5 × (730 × $0.0216 + 8 × $0.096)` です。WSSの接続開始はCloudFrontのプロキシリクエストとして数え、オリジンへの転送とともに有料で計算しました。端末へ返す通話準備のデータも月32 GBと仮定し、従量制CloudFrontの月1 TBの下り無料枠が空いている想定です。[EC2・EBSの東京単価（CSV）](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/20261201195509/ap-northeast-1/index.csv)・[CloudFrontの単価（CSV）](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonCloudFront/current/index.csv)・[WebSocketの課金区分](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/billing-and-usage-interpreting.html)・[無料枠の対象](https://aws.amazon.com/jp/cloudfront/faqs/)

試算では、端末がルームIDに応じて接続先のサーバーを選ぶ構成を想定しました。待機や再接続を含むピーク時の負荷と、障害時の引き継ぎは未検証です。

### 中継が増えると月額はどう変わるか

実測欄の送受信バイト数は、直接通話の1件で発信側のiPhoneが観測した値です。費用試算用には、Cloudflare Realtime TURNから両端末に送る課金対象データを、1通話あたり合計で平均2 Mbps（中継1分あたり15 MB）と別途仮定しました。

月500万分の10%を中継すると7,500 GBです。同社の映像配信サービスと共有する無料枠1,000 GBを全量使えるとすると、TURN費は `(7,500 − 1,000) × $0.05 = $325` です。[TURNの課金対象と単価](https://developers.cloudflare.com/realtime/turn/faq/)・[共有無料枠](https://developers.cloudflare.com/realtime/sfu/platform/pricing/)

同じ条件で中継率が30%になると月$1,165.80（174,870円）、すべての通話を中継すると月$3,790.80（568,620円）です。どちらもシグナリング費用を含めています。

## まとめ（わかったこと）

モバイル回線同士でも、IPv6/UDPとIPv4/UDPで直接通話できました。利用者のどの組み合わせでもIPv6で直接つながるなら、TURNは不要です。ただ、IPv6が使える端末同士でも、ファイアウォールなどで通信が通らないことはあります。

今回の実機検証で分かったのは、試した組み合わせで直接通話が成立したことまでです。IPv6で直接接続の成功率がどれくらい上がるかを知るには、端末と回線の条件をそろえて、IPv6の有無を切り替えながら比較する必要があります。中継費を見積もるには、直接つながらなかった件数に加えて、中継した時間と転送量も測りたいです。

検証に使ったiPhoneアプリとシグナリングサーバーのコード、セットアップ手順はGitHubにまとめています。[VideoChatPoC（GitHub）](https://github.com/HikaruSato/VideoChatPoC)
