# docker-janitor

Jenkins Node など、Docker を使う CI 用 VM のディスクを守るための Docker お掃除スクリプトです。
Ruby の標準ライブラリだけで動く **単一ファイル** (`docker_janitor.rb`) なので、各ノードにコピーするだけで使えます。
cron への登録は、簡易インストーラ (`install.rb`) で行えます。

## 機能

- 一定日数使われていない **Docker イメージ** を削除する(デフォルト 30 日)
- 一定日数使われていない **Docker ボリューム** を削除する(デフォルト 30 日)
- `--purge-tmp-volumes` を指定すると、名前が `*_tmp` のボリュームを最終使用日に関係なく削除する
- `docker builder prune` と `docker system prune` を実行する(`--skip-prune` で無効化)
- `--dry-run` で、何も削除せずに削除予定だけをログ出力する
- 削除の直前に、そのリソースがコンテナから使われていないことを再確認する
- 削除するものと理由を、削除の前に標準出力へログ出力する
- 多重起動を防止する(前回の実行が終わっていなければスキップ)
- 状態ファイルは使わない(簡易的な判定のみ)

## 動作要件

- Ruby 2.7 以上(標準ライブラリのみ。gem のインストールは不要)
- docker CLI。実行ユーザが docker を操作できること
- **root での実行を推奨**します。ボリュームの最終更新時刻を読むために `/var/lib/docker` の読み取り権限が必要で、root 以外では作成日時だけで判定することになります。

## インストール(cron への登録)

```bash
# 1. 削除対象を確認する(初回は必ず実行すること)
sudo ruby docker_janitor.rb --dry-run

# 2. cron に登録する(/etc/cron.d/docker-janitor を作成する)
sudo ruby install.rb
```

`install.rb` の動作:

- root 以外で実行すると、警告を出して終了します。
- `/etc/cron.d/docker-janitor` が既に存在する場合は、上書きするかを確認します(`-y` / `--yes` で確認を省略)。
- `docker_janitor.rb` は、`install.rb` と同じディレクトリにあるものを使います。別の場所に置く場合は `--script` で指定します。
- cron から使う ruby は、`install.rb` を実行した ruby のパスです(rbenv などにも対応)。`--ruby` で変更できます。

```bash
sudo ruby install.rb --script /opt/docker_janitor.rb
sudo ruby install.rb --yes          # 確認なしで上書き
```

### 作成される cron の内容

```cron
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 毎月 1 日 02:00: *_tmp ボリュームも、最終使用日に関係なく削除する
0 2 1 * * root sleep $(shuf -i 0-1800 -n 1) && /usr/bin/ruby /opt/docker_janitor.rb --purge-tmp-volumes --no-timestamp 2>&1 | logger -t docker-janitor

# 毎日 03:30: 30 日以上使われていないイメージ・ボリュームを削除する
30 3 * * * root sleep $(shuf -i 0-1800 -n 1) && /usr/bin/ruby /opt/docker_janitor.rb --no-timestamp 2>&1 | logger -t docker-janitor
```

- **ランダム秒数のスリープ:** 複数の VM で同じ時刻に一斉実行すると、レジストリや共有ストレージに負荷が集中します。
  cron の起動直後に、`shuf` で 0〜1800 秒のランダムな時間だけ待つことで、実行時刻を分散しています。
  `shuf` は GNU coreutils に含まれ、Ubuntu には標準で入っています。`%` を使わないので、crontab のエスケープも不要です。
- **ログは syslog へ:** `logger -t docker-janitor` で syslog に送ります。専用のログファイルは作らないので、ログローテーションの設定は不要です。
  ログは `journalctl -t docker-janitor`(または `grep docker-janitor /var/log/syslog`)で確認できます。
- **月次を日次より前に:** 月次(02:00)を日次(03:30)より前の時刻にしてあります。
  同じ実行が重なると、後から起動したほうは多重起動防止でスキップされるため、月次の実行が日次に潰されないようにするためです。

手動で crontab を書く場合も、上の 2 行をそのまま使えます。`/etc/cron.d/` に置く場合は、ユーザ名(`root`)を 6 番目のフィールドに書きます。
止めたいときは、`sudo rm /etc/cron.d/docker-janitor` を実行してください。

## 使い方

```bash
# まず dry-run で削除対象を確認する
sudo ruby docker_janitor.rb --dry-run

# 通常実行(イメージ・ボリュームとも 30 日、builder / system prune あり)
sudo ruby docker_janitor.rb

# 日数を変える
sudo ruby docker_janitor.rb --days 14
sudo ruby docker_janitor.rb --image-days 14 --volume-days 60

# *_tmp ボリュームを、最終使用日に関係なく削除する(コンテナが使用中のものは除く)
sudo ruby docker_janitor.rb --purge-tmp-volumes

# prune を実行しない
sudo ruby docker_janitor.rb --skip-prune
```

### オプション

| オプション | 説明 |
|---|---|
| `--days N` | イメージ・ボリューム共通の未使用日数(デフォルト 30) |
| `--image-days N` | イメージの未使用日数(`--days` より優先) |
| `--volume-days N` | ボリュームの未使用日数(`--days` より優先) |
| `--purge-tmp-volumes` | `*_tmp` ボリュームを、最終使用日に関係なく削除する(コンテナが使用中のものは除く) |
| `-n`, `--dry-run` | 何も削除せず、削除予定だけをログ出力する |
| `--skip-prune` | `docker builder prune` / `docker system prune` を実行しない |
| `--lock-file PATH` | 多重起動防止のロックファイル(デフォルト `/tmp/docker_janitor.lock`) |
| `--no-timestamp` | ログ行の先頭の時刻を出力しない(syslog など、時刻が付く出力先向け) |
| `-v`, `--verbose` | 保持するリソースの判定など、詳細をログ出力する |
| `-h`, `--help` | ヘルプを表示する |

終了コード: `0` 正常 / `1` 削除の失敗や docker への接続エラー / `2` 引数エラー

## 「最後に使用された日時」の判定

Docker 自体は、イメージやボリュームの最終使用日時を記録していません。
このスクリプトは、状態ファイルなどを使わず、取得できる時刻のうち **最も新しいもの** を最終使用日時とみなします。

| 対象 | 判定に使う時刻 |
|---|---|
| イメージ | `LastTagTime`(pull / build / tag した時刻) |
| ボリューム | 作成日時、およびボリューム直下ディレクトリの更新時刻(root で実行したときのみ) |

- どの時刻を根拠にしたかは、削除ログに `根拠: last_tag_time` のように出力されます。
- 判定材料がないイメージ・ボリュームは、削除せずに保持します(警告がログに出ます)。
- ボリューム直下のディレクトリの更新時刻は、直下のファイルやディレクトリが増減したときだけ変わります。深い階層の更新は反映されません。

### 運用上の挙動

- テスト用のコンテナは短時間で消えるため、実行時に動いていないものは「使われていない」と判定されます。
  そのため、**毎日使っているボリュームでも、作成(または最終更新)から `--days` 日が過ぎると削除されます**。
- 削除されたキャッシュ用のボリューム(`vendor`、`node_modules`、`packs` など)は、次回のテストで空のボリュームとして作り直されます。
  実質的に「約 `--days` 日ごとにキャッシュが作り直される」運用になります。
- 削除の直前に使用中かどうかを再確認するので、**テスト実行中のボリュームやイメージは削除されません**。
- Node に消えて困るデータがないことを前提にしています。中身を残したいボリュームがある場合は、日数を長くするか、このスクリプトの対象から外してください。

## 注意事項

- `docker system prune` は、**日数に関係なく** 停止中のコンテナ、dangling イメージ、未使用のネットワークを削除します。
  イメージ・ボリュームの日数判定は、この prune には効きません。
- `docker builder prune` は、未使用のビルドキャッシュを削除します。次回のビルドが遅くなることがあります。
- 削除には `-f` を使いません。使用中のものは、docker 側でも削除が拒否されます。
- `--purge-tmp-volumes` を付けても、いまコンテナが使っている `*_tmp` ボリュームは削除されません(docker が削除を拒否するため)。
- イメージは、同じ ID を指す全てのタグを外したときに実体が消えます。
  共有されているレイヤーは、他のイメージが使っている間は残ります。

## 設計

標準ライブラリだけの単一ファイルですが、責務ごとにクラスを分けています。

| クラス | 責務 |
|---|---|
| `CliParser` / `Config` | 引数の解釈と設定値 |
| `Log` | 標準出力へのログ(DRY-RUN の表示を含む) |
| `ShellRunner` | 外部コマンドの実行 |
| `CommandExecutor` / `DryRunExecutor` | 変更系コマンドの実行。本番用と dry-run 用を差し替える |
| `DockerQuery` | docker への読み取り専用の問い合わせ |
| `LastUsedEstimator` / `AgePolicy` | 最終使用日時の推定、期限の判定 |
| `ResourceCleaner`(`ImageCleaner` / `VolumeCleaner`) | 判定 → 使用中の再確認 → ログ → 削除、という共通の流れ |
| `PruneTask`(`BuilderPruneTask` / `SystemPruneTask`) | prune の実行 |
| `ProcessLock` | 多重起動の防止 |
| `Application` | オブジェクトの組み立てと実行順序 |

`install.rb` は、`CliParser`(引数)、`CronFile`(cron ファイルの内容)、`Prompter`(上書き確認)、`Installer`(検証と書き込み)に分かれています。

## ライセンス

[LICENSE](LICENSE) を参照してください。
