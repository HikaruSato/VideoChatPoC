# VideoChat PoC

iPhone間の1対1ビデオ通話で、WebRTCが選択した直接経路とTURN中継を比較する。IPv4のみの環境とデュアルスタック環境で直接接続率を測り、中継の転送量と費用を見積もる。

## 構成

```mermaid
flowchart LR
    A["iPhone A（SwiftUI / WebRTC Native）"]
    B["iPhone B（SwiftUI / WebRTC Native）"]
    S["Node.js シグナリング"]
    D["STUN"]
    T["TURN（任意）"]
    A <-->|WS / WSS| S
    B <-->|WS / WSS| S
    A -. 候補収集 .-> D
    B -. 候補収集 .-> D
    A <-->|直接 DTLS-SRTP| B
    A <-->|中継時 DTLS-SRTP| T
    T <-->|中継時 DTLS-SRTP| B
```

シグナリングはルーム参加、SDP、ICE候補、切断を扱う。ブラウザ検証ページも同じサーバーが配信する。ルームIDは128ビットの乱数から作る共有シークレットで、ルームの状態は単一プロセスのメモリに保持する。

iOSには [stasel/WebRTC 158.0.0](https://github.com/stasel/WebRTC/releases/tag/158.0.0) を採用した。SwiftPMで版とバイナリのチェックサムを固定でき、上流のビルドとコミットを追跡しつつ、PeerConnectionやStatsのネイティブAPIを直接利用できる。[LiveKit配布版](https://github.com/livekit/webrtc-xcframework/releases/tag/150.7871.08) と [上流からの自前ビルド](https://webrtc.googlesource.com/src/+/refs/heads/main/docs/native-code/ios/README.md) も比較し、PoCのビルド負担と上流への追跡性を重視した。

## ローカルで動かす

必要な環境は Node.js 24、macOS上のXcode、iOS 18以降のiPhone。最初のSwiftPM解決にはGitHubへの接続が必要。

```bash
cd signaling
npm ci
npm test
HOST=0.0.0.0 npm start
```

`GET /healthz` は起動確認、`/ws` はシグナリング、`/` はブラウザ検証ページ。既定のバインドは `127.0.0.1:8080`。同じLANのiPhoneを接続するときは上記のように待受を変更する。

1. `ios/VideoChatPoC.xcodeproj` を開き、`VideoChatPoC` の **Signing & Capabilities** で自分の開発チームを選ぶ。必要に応じてBundle Identifierを自分のチーム用に変更する。
2. iPhoneをMacに接続し、開発者モードを有効にして、2台にアプリをビルド・インストールする。
3. 同じWi-Fiで、両端末に `ws://<MacのプライベートIPv4>:8080/ws` または `ws://<MacのLocalHostName>.local:8080/ws` を入力する。Macのローカル名は `scutil --get LocalHostName` で確認できる。カメラ、マイク、ローカルネットワークを許可する。
4. 片側でルームIDを生成してもう一方に共有する。2台で同じモードを選んで通話開始し、双方の映像・音声とミュート、カメラ切替、終了通知を確認する。
5. ブラウザで試す場合はMacの `http://localhost:8080` または公開時のHTTPSページを開き、iPhone側をMode Aにする。ブラウザのカメラ・マイクにはHTTPSまたはlocalhostが必要。

署名なしビルドとStats・ログの単体テストはリポジトリルートから実行できる。

```bash
xcodebuild -project ios/VideoChatPoC.xcodeproj -scheme VideoChatPoC \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
swift test --package-path ios
```

## iPhoneで通話を録画

1. 録画対応版のiPhoneアプリ同士で通話を開始する。
2. 保存したい側で **録画** を押し、相手が **許可** を選ぶ。双方に録画の状態が表示される。
3. どちらかが **停止** を押すか、通話を終了すると保存が始まる。映像は左右に並べ、双方の音声をミックスして1本のMP4にする。
4. 接続画面の **録画を見る** で再生・共有する。ファイルアプリでは **このiPhone内 → VideoChat PoC → Recordings** に表示される。録画は開始を要求したiPhoneのフォルダに保存される。

録画データは端末内で処理する。録画通知と許可はWebRTCデータチャネルで交換する。録画を使うには双方に録画対応版が必要。フォアグラウンドの通話が対象で、バックグラウンドに移ると通話と録画を終了する。

## 別ネットワークからWSSで接続

ローカルサーバーを起動し、同じMacで次を実行する。

```bash
cloudflared tunnel --url http://127.0.0.1:8080
```

表示された `https://<名前>.trycloudflare.com` をブラウザで開き、iPhoneには `wss://<名前>.trycloudflare.com/ws` を入力する。URLは起動ごとに変わる。アプリの平文WSは開発用のプライベートIPv4、localhost、`.local` に限定している。このHTTPトンネルを通るのはシグナリングと検証ページの通信で、メディア経路とTURNポートは独立している。[Quick Tunnels](https://developers.cloudflare.com/tunnel/get-started/quick-tunnels/) · [WebSockets](https://developers.cloudflare.com/network/websockets/)

## AWSにデプロイ

`infra/` のCDKスタック `VideoChatPoC` は、CloudFrontの標準ドメインでブラウザ版をHTTPS、シグナリングをWSSで公開する。CloudFront VPCオリジンから、プライベートサブネットのEC2のNode.jsサービスへ転送する。EC2はパブリックIPを持たず、S3ゲートウェイエンドポイント経由でシグナリングの配布物とAmazon Linuxのパッケージを取得する。WebRTCのメディア経路は端末間の直接接続、または端末側で別途設定したTURNを使う。[CloudFront VPCオリジンのWebSocket対応](https://aws.amazon.com/about-aws/whats-new/2026/05/amazon-cloudfront-websockets-vpc-origins/)

Node.js 24とAWS CLIが必要。デプロイ先のアカウントとリージョンで、CDKのブートストラップを済ませておく。東京リージョンではCloudFront VPCオリジンが使えるAZを指定する。以下は `ap-northeast-1a` のAZ IDが `apne1-az4` の環境の例。[CDKのブートストラップ](https://docs.aws.amazon.com/cdk/v2/guide/bootstrapping-env.html) · [VPCオリジンの対応AZ](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html)

```bash
npm ci --prefix signaling
npm ci --prefix infra
npm --prefix infra run package:signaling
AWS_PROFILE=default AWS_REGION=ap-northeast-1 npm --prefix infra run cdk -- deploy -c availabilityZone=ap-northeast-1a
```

配布内容を更新するときは再度 `package:signaling` を実行してからデプロイする。更新時はCloudFrontのURLを維持してEC2とVPCオリジンを切り替える。ルームは単一プロセスのメモリに保持するため、切り替え時の通話には再参加が必要になる。

CloudFormation出力の `BrowserUrl` をブラウザで開き、iPhoneのシグナリングURLには `WebSocketUrl` を入力する。ブラウザの相手を招待するには、iPhoneでMode Aを選んでルームIDを生成し、**Web招待をコピー** を押す。Web版のURLとルームIDが入った案内文をメッセージに貼り付けて送れる。

疎通は次のコマンドで確認できる。

```bash
node signaling/scripts/smoke.mjs https://<CloudFrontのドメイン>
```

確認項目はヘルスチェック、ブラウザ版、WebSocket接続、同一ルームの2台参加、3台目の拒否、SDP・ICEの転送、切断通知。東京の `t4g.nano` と8 GBのgp3を730時間換算すると、固定費の目安は **月額4.71 USD**。S3・CloudFrontの従量分や税は別。検証が終わって環境が不要になったら、同じAWSプロファイルとAZ指定で `cdk destroy` を実行する。[EC2料金](https://aws.amazon.com/ec2/pricing/on-demand/) · [EBS料金](https://aws.amazon.com/ebs/pricing/) · [CloudFront料金](https://aws.amazon.com/cloudfront/pricing/)

## STUN / TURN

| モード | 動作 |
| --- | --- |
| A · P2P Only | STUNを設定して、直接候補で接続する。接続できなければ失敗として記録する。 |
| B · P2P + TURN | STUNと入力したTURNを標準ICEで使用する。直接候補に高い優先度があるが、実際に選ばれる経路は到達性とICEの進行に依存する。TURN未入力時は直接接続のみ試す。 |
| C · TURN Only | リレー専用ポリシーを使用する。TURN URL、ユーザー名、パスワードを入力するまで開始できない。 |

既定のSTUNは `stun:stun.cloudflare.com:3478`。複数URLを使うときはカンマか空白で区切る。ブラウザ検証ページのSTUNは `?stun=stun%3Astun.example.net%3A3478` で上書きできる。IPv6候補の比較では、使用するSTUNのDNSと接続性を事前に確認し、比較中は同じ設定を使う。[Cloudflare STUN/TURNの接続先](https://developers.cloudflare.com/realtime/turn/)

TURNを使うには、到達可能な認証付きTURNサービスを用意し、両端末のICE設定にURLと認証情報を手入力する。例は `turn:turn.example.net:3478?transport=udp`、TLSは `turns:turn.example.net:5349?transport=tcp`。資格情報はアプリのメモリ内に保持する。マネージドTURNでは検証用の短期資格情報も使用できる。

coturnを使う場合の構成例。公開IPを持つホストで起動し、リスナーポートと中継範囲をファイアウォールで通す。NAT配下では `external-ip=公開IPv4/内部IPv4` を設定し、同じポート番号で転送する。TLSを使う場合は証明書と秘密鍵を追加し、5349/TCPを許可する。以下の値は検証環境に置き換える。

```ini
listening-port=3478
realm=turn.example.net
fingerprint
lt-cred-mech
user=poc:REPLACE_WITH_A_RANDOM_PASSWORD
relay-ip=203.0.113.20
min-port=49160
max-port=49200
no-multicast-peers
```

`turnserver -c turnserver.local.conf` で起動する。IPv6リレーも検証する場合は、coturnのリスナーと中継アドレスに到達可能なIPv6を構成する。[coturn公式設定](https://github.com/coturn/coturn/blob/master/examples/etc/turnserver.conf)

## 実機検証

| 条件 | 主な確認項目 |
| --- | --- |
| 同一Wi-Fi | Mode Aで双方向の音声・映像。プレビュー、マイク・カメラ切替、終了後の再参加。 |
| 別々のWi-Fi | WSSで参加。Mode AとBを反復し、経路と成否を記録。 |
| Wi-Fiとモバイル、モバイル同士 | 各条件を個別に記録し、A/Bを比較。Mode Cを使って中継での到達性と品質を確認。 |
| デュアルスタックとIPv4のみ | 管理できるルーターでIPv6の有無を切り替え、端末、回線、STUN、通話長を揃えて比較。Wi-Fiの比較では端末のモバイル通信をオフにする。 |
| 直接接続できない条件 | 管理できるネットワークで端末間の経路を制限し、Mode Aの失敗、Mode Bのリレー選択、Mode Cの中継を確認。 |
| ブラウザとiPhone | Mode Aで双方向の音声・映像、切断通知を確認。 |

毎回新しいルームIDを使い、検証条件を両端末で設定する。接続が確立したら1分など一定時間を計測し、同じ条件で複数回繰り返す。デバッグ画面のローカル・リモート候補がともにIPv6で、経路がP2Pと判定された試行を「IPv6直接」とする。IPv4も同様に扱う。アドレスが取得できない場合はファミリーを不明として集計する。モバイル回線のNAT64やVPN、IPv6ファイアウォールは別途記録する。ICEの優先順位とSDPは標準のまま使用する。[RFC 8445](https://www.rfc-editor.org/rfc/rfc8445) · [RFC 8421](https://www.rfc-editor.org/rfc/rfc8421)

## 指標とJSON

| 指標 | 取得元と計算 |
| --- | --- |
| 経路 | メディアの `transport.selectedCandidatePairId` が参照するペア。片側でもrelayならTURN。両側がhost/srflx/prflxならP2P。 |
| 送受信バイト | WebRTCのトランスポートカウンターを集計元とし、BUNDLEで共有されるIDは一度だけ集計する。 |
| ビットレート | 送信・受信それぞれのカウンター差分 × 8 ÷ サンプル間の秒数。初回・カウンター切替時は不明。 |
| RTT | 選択ペアの `currentRoundTripTime` をミリ秒に変換。 |
| 損失率 | 受信RTPの音声・映像の差分を合計し、損失数 ÷ (受信数 + 損失数) × 100。遅着などで差分損失が負の場合は0%を下限とする。 |
| ジッター・映像 | 受信音声と映像の `jitter` を別々に表示。映像のサイズ・fpsは送信・受信RTPが報告する場合に表示。 |
| 時間 | 接続は2人揃った `ready` から初回のPeerConnection接続まで。通話はその接続から終了まで。参加待ち時間を除く。メディア接続の待機上限は30秒。 |

デバッグ画面で **JSONを共有** を選ぶ。形式は `schemaVersion` と試行の配列 `attempts`。発信・応答端末の行は同じ `sessionId` を持つので、通話単位の集計では1件にまとめる。相手の参加前に終了した試行はローカルの `id` で追跡できる。初回接続できた試行の `outcome` は `success` で、その後の切断理由は `endReason` を参照する。参加前の取消やアプリ中断は別の結果型を使う。

標準のJSONと端末内ログはIP文字列を含まず、候補種別、IPファミリー、`addressMasked` を記録する。デバッグ画面はStatsが提供する実IPを表示する。共有時に明示的に選んだ場合、同じアプリ起動中の最新試行に限り、`unmaskedLatestAttempt` に実IPを追加できる。ルームID、SDP、TURN資格情報はJSONの対象外。

## 転送費用の評価

1. 回線条件とアドレス構成ごとに、Mode Aの成功・失敗、実際のP2P IPv4・IPv6、不明を件数と割合で示す。途中取消と相手の未参加は別集計とし、モードごとに分母を明記する。
2. TURNを設定したMode Bの同じ条件で、直接とリレーの件数を比較する。途中で経路が変わった通話は別集計にする。Mode Aの不成立とMode Bのリレー成功が同条件で再現するかも確認する。
3. 同じ通話時間・品質でMode Cを測り、TURN側の該当通話の送信バイトから平均課金対象GBを算出する。送受信の両端末ログをそのまま足すと同じメディアを重複して数える。端末のカウンターは品質・通信量比較に使い、請求の推計にはTURN計測とプロバイダーの課金方向を使う。
4. `中継費用 = 想定通話数 × TURN使用率 × 中継通話あたり課金対象GB × GB単価` を条件別に求め、全通話中継の基準と比較する。固定費、リージョン間転送、シグナリング費用は別途計上する。

## 既知の制約

- 1対1・フォアグラウンドの検証用。再接続は同じルームへの手動再参加で行う。アカウント、Push通知、バックグラウンド着信は対象外。
- ICE候補のIPは端末やネットワークの制約で欠落しうる。選択ペアのアドレスファミリーは候補の属性に限定される。NAT64やTURNまでの経路にはネットワーク側の観測が必要。
- Statsのサンプリング間に起きる短い経路変更や、終了直前の一部通信量は取得できない場合がある。

## 検証状況

| 検証 | 結果 |
| --- | --- |
| Node.jsのビルドとWebSocket結合テスト | 3件成功。2台参加、3台目の拒否、モード不一致、SDP・ICE配送、切断・再参加を確認。 |
| StatsとJSONの単体テスト | Swiftの5件成功。選択ペア、IPv4/IPv6とTURNの判定、カウンター、IPマスクを確認。 |
| iOSのビルドと起動 | Xcode 27.1で実機・シミュレーター向けにビルドし、iPhone 16eとシミュレーターで起動を確認。Xcode 27.2でのビルドは未確認。 |
| ブラウザ同士 | Chromeのテストメディアで双方向の映像・音声、直接ICE候補、マイク・カメラ切替、切断通知を確認。 |
| AWS 東京リージョン | CloudFrontの公開HTTPS/WSSでブラウザページ、2台参加、3台目の拒否、SDP・ICE転送、切断通知を確認。Chrome同士の双方向通話もMode Aで成立。 |
| iPhone 16e × Chrome | Mode Aで双方向の映像・音声と終了通知を確認。WSSでシグナリングし、メディアはP2Pで接続。iPhoneの選択ペアは当初TCPで、通話中にIPv4/UDPへ切り替わった。 |
| 実機の検証ログ | 接続0.986秒、通話33.959秒、送信7,495,247バイト、受信2,305,189バイトを記録。経路変更とIPマスクを確認。 |
| iPhone 16e × iPhone SE（第3世代、iOS 26.2） | Mode AでP2P通話が成立。両端末で同じ試行IDを照合し、最終選択ペアの両候補が `host`・IPv4・UDPであることを確認。接続は16eで1.207秒、SEで0.974秒。通話は約6.9秒。 |
| iPhone 16e × iPhone SE（モバイル回線とWi-Fi） | AWSのWSSを使い、Mode Aで約30秒の通話が成立。共通の試行IDを照合し、両端末でTURN設定なし、`host` 同士のIPv4/UDP直接経路を確認。接続は16eで0.864秒、SEで0.883秒。回線構成は検証者の申告。 |
| 今後の実機比較 | IPv6の直接経路、モバイル回線同士の通話、Mode B/Cの結果、実測費用を引き続き検証する。 |

iPhoneでシグナリングエラー `-1004` が出た場合は、同じホスト・ポートの `/healthz` をSafariで開いてLAN到達性を確認する。LAN経由の接続が使えない場合は、WSS構成でシグナリングを試せる。この検証ではLAN経由のシグナリングがペア成立前に失敗し、WSSへ切り替えた試行で通話が成立した。
