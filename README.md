# docker-janitor

Jenkins Node など、Docker を使う CI 用 VM のディスクを守るための Docker お掃除スクリプトです。
Ruby の標準ライブラリだけで動く **単一ファイル** (`docker_janitor.rb`) なので、各ノードにコピーするだけで使えます。

## 機能

- 一定日数使われていない **Docker イメージ** を削除する(デフォルト 30 日)
- 一定日数使われていない **Docker ボリューム** を削除する(デフォルト 30 日)
- `--purge-tmp-volumes` を指定すると、名前が `*_tmp` のボリュームを最終使用日に関係なく削除する(指定しなければ、他のボリュームと同じく日数で判定する)
- `docker builder prune` と `docker system prune` を実行する(`--skip-prune` で無効化)
- `--dry-run` で、何も削除せずに削除予定だけをログ出力する
- 削除の直前に、そのリソースがコンテナから使われていないことを再確認する
- 削除するものと理由を、削除の前に標準出力へログ出力する
- 多重起動を防止する(前回の実行が終わっていなければスキップ)

## 動作要件

- Ruby 2.7 以上(標準ライブラリのみ。gem のインストールは不要)
- docker CLI。実行ユーザが docker を操作できること(root または `docker` グループ)

## インストール

```bash
sudo install -m 0755 docker_janitor.rb /opt/docker_janitor.rb
```

## 使い方

```bash
# まず dry-run で削除対象を確認する(初回は必ず実行すること)
ruby docker_janitor.rb --dry-run

# 通常実行(イメージ・ボリュームとも 30 日、builder / system prune あり)
ruby docker_janitor.rb

# 日数を変える
ruby docker_janitor.rb --days 14
ruby docker_janitor.rb --image-days 14 --volume-days 60

# *_tmp ボリュームを、最終使用日に関係なく削除する(コンテナが使用中のものは除く)
ruby docker_janitor.rb --purge-tmp-volumes

# prune を実行しない
ruby docker_janitor.rb --skip-prune
```

### オプション

| オプション | 説明 |
|---|---|
| `--days N` | イメージ・ボリューム共通の未使用日数(デフォルト 30) |
| `--image-days N` | イメージの未使用日数(`--days` より優先) |
| `--volume-days N` | ボリュームの未使用日数(`--days` より優先) |
| `--purge-tmp-volumes` | `*_tmp` ボリュームを、最終使用日に関係なく削除する(コンテナが使用中のものは除く) |
| `-n`, `--dry-run` | 何も削除せず、削除予定だけをログ出力する(状態ファイルも保存しない) |
| `--skip-prune` | `docker builder prune` / `docker system prune` を実行しない |
| `--observe-only` | 使用状況の記録だけを行い、削除はしない(短い間隔の cron 向け) |
| `--state-file PATH` | 状態ファイルのパス(デフォルト `~/.docker_janitor/state.json`) |
| `-v`, `--verbose` | 保持するリソースの判定など、詳細をログ出力する |
| `-h`, `--help` | ヘルプを表示する |

終了コード: `0` 正常 / `1` 削除の失敗や docker への接続エラー / `2` 引数エラー

## 「最後に使用された日時」の判定

Docker 自体は、イメージやボリュームの最終使用日時を記録していません。
そのため、このスクリプトは状態ファイル(JSON)に使用状況を記録し、次の中で **最も新しい時刻** を最終使用日時とみなします。

| 対象 | 判定に使う時刻 |
|---|---|
| 共通 | 停止中を含むコンテナから参照されているのを観測した時刻(状態ファイルに記録) |
| イメージ | `LastTagTime`(pull / build / tag した時刻) |
| ボリューム | 作成日時、およびボリューム直下ディレクトリの更新時刻(`/var/lib/docker` を読める場合のみ) |
| 上記がどれも無い場合 | このスクリプトが初めてそのリソースを見た時刻 |

どの時刻を根拠にしたかは、削除ログに `根拠: last_tag_time` のように出力されます。

### シンプルな運用(`--observe-only` なし)

`--observe-only` を使わず、日次の実行だけで運用することもできます。その場合の挙動は次のとおりです。

- テスト用のコンテナは短時間で消えるため、実行時に動いていないものは「使われていない」と判定されます。
  そのため、**毎日使っているボリュームでも、作成(または最終更新)から `--days` 日が過ぎると削除されます**。
- 削除されたキャッシュ用のボリューム(`vendor`、`node_modules`、`packs` など)は、次回のテストで空のボリュームとして作り直されます。
  実質的に「約 `--days` 日ごとにキャッシュが作り直される」運用になります。
- 削除の直前に使用中かどうかを再確認するので、**テスト実行中のボリュームやイメージは削除されません**。
- 消えて困るデータが Node にない前提であれば、これで十分です。`*_mysql_data` のように、中身を残したいボリュームがある場合だけ、日数を長くするか `--observe-only` を併用してください。

使用状況をより正確に観測したい場合は、`--observe-only` を数分おきに実行します(`*/10 * * * * root sleep $(shuf -i 0-120 -n 1) && ruby /opt/docker_janitor.rb --observe-only ...`)。

## cron での定期実行(ランダム秒数スリープ付き)

複数の VM で同じ時刻に一斉実行すると、レジストリや共有ストレージに負荷が集中します。
cron で起動した直後にランダムな秒数だけ `sleep` してから実行することで、実行時刻を分散できます。

### 書き方 1: `shuf` を使う(推奨)

`shuf` は GNU coreutils に含まれ、Ubuntu には標準で入っています。
`%` を使わないので、crontab のエスケープを気にする必要がありません。

`/etc/cron.d/docker-janitor`:

```cron
# 実行ユーザ(root)を 6 番目のフィールドに書く cron.d 形式
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# 毎日 03:30 に掃除する(0〜1800 秒のランダム待機)
30 3 * * * root sleep $(shuf -i 0-1800 -n 1) && ruby /opt/docker_janitor.rb --state-file /var/lib/docker-janitor/state.json >> /var/log/docker_janitor.log 2>&1

# 毎月 1 日 02:00 に *_tmp ボリュームも削除する(0〜1800 秒のランダム待機)
0 2 1 * * root sleep $(shuf -i 0-1800 -n 1) && ruby /opt/docker_janitor.rb --purge-tmp-volumes --state-file /var/lib/docker-janitor/state.json >> /var/log/docker_janitor.log 2>&1
```

### 書き方 2: bash の `$RANDOM` を使う

cron のデフォルトのシェルは `/bin/sh`(Ubuntu では dash)で、`$RANDOM` が使えません。
`SHELL=/bin/bash` を指定し、さらに crontab 内の **`%` は `\%` とエスケープ** する必要があります。

```cron
SHELL=/bin/bash

30 3 * * * root sleep $((RANDOM \% 1800)) && ruby /opt/docker_janitor.rb --state-file /var/lib/docker-janitor/state.json >> /var/log/docker_janitor.log 2>&1
```

### 注意点

- 待機する秒数の上限は、次の実行までの間隔よりも **十分に短く** してください。
  `--observe-only` を 10 分おきに実行する場合、待機は 0〜120 秒程度が目安です。
- 同じ状態ファイルを使う実行同士は、ファイルロックで多重起動を防いでいます。
  前回の実行が終わっていない場合、次の実行は警告を出して何もせずに終了します。
- 状態ファイルは、cron の実行ユーザごとに 1 つにしてください。
  上の例では `--state-file /var/lib/docker-janitor/state.json` で明示しています(ディレクトリは自動作成されます)。
- 月次の `--purge-tmp-volumes` 実行(02:00)は、日次の実行(03:30)より前の時刻にしてあります。
  同じ状態ファイルを使う実行が重なると後から起動したほうがスキップされるため、月次の実行が日次の実行に潰されないようにするためです。
- 初回は、cron に登録する前に手動で `--dry-run` を実行して、削除対象を確認してください。

### ログのローテーション

`/etc/logrotate.d/docker-janitor`:

```
/var/log/docker_janitor.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
```

## 注意事項

- `docker system prune` は、**日数に関係なく** 停止中のコンテナ、dangling イメージ、未使用のネットワークを削除します。
  イメージ・ボリュームの日数判定は、この prune には効きません。
- `docker builder prune` は、未使用のビルドキャッシュを削除します。次回のビルドが遅くなることがあります。
- 削除には `-f` を使いません。使用中のものは、docker 側でも削除が拒否されます。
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
| `StateStore` | 状態ファイル(最終使用の観測記録)の読み書き |
| `UsageObserver` / `LastUsedResolver` / `AgePolicy` | 使用状況の観測、最終使用日時の推定、期限の判定 |
| `ResourceCleaner`(`ImageCleaner` / `VolumeCleaner`) | 判定 → 使用中の再確認 → ログ → 削除、という共通の流れ |
| `PruneTask`(`BuilderPruneTask` / `SystemPruneTask`) | prune の実行 |
| `ProcessLock` | 多重起動の防止 |
| `Application` | オブジェクトの組み立てと実行順序 |

## ライセンス

[LICENSE](LICENSE) を参照してください。
