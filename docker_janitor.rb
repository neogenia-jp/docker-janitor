#!/usr/bin/env ruby
# frozen_string_literal: true

# docker_janitor.rb - Jenkins Node 向け Docker お掃除スクリプト
#
# 機能:
#   * 一定日数使われていない Docker イメージ / ボリュームを削除する
#   * --purge-tmp-volumes 指定時は、*_tmp ボリュームを最終使用日に関係なく削除する
#     (未指定時は、他のボリュームと同じく日数で判定する)
#   * docker builder prune / docker system prune を実行する(--skip-prune で無効化)
#   * --dry-run で何も削除せず、削除予定だけをログ出力する
#
# 「最後に使用された日時」について:
#   Docker 自体は最終使用日時を記録していないため、本スクリプトは状態ファイル
#   (JSON) に「コンテナ(停止中含む)から参照されているのを観測した時刻」を記録し、
#   以下の中で最も新しい時刻を最終使用日時とみなす。
#     - 観測した最終使用時刻(状態ファイル)
#     - イメージ: Metadata.LastTagTime (pull / build / tag した時刻)
#     - ボリューム: CreatedAt, マウントポイント直下ディレクトリの mtime
#     - 上記がどれも無い場合: 本スクリプトが初めて見た時刻
#   テスト用コンテナは短時間で消えることが多いので、--observe-only を
#   数分おきに cron 実行して観測精度を上げることを推奨する。
#
# cron 例 (root もしくは docker グループのユーザで実行):
#   */10 * * * * ruby /opt/docker_janitor.rb --observe-only            >> /var/log/docker_janitor.log 2>&1
#   30 3 * * *   ruby /opt/docker_janitor.rb                           >> /var/log/docker_janitor.log 2>&1
#   0 4 1 * *    ruby /opt/docker_janitor.rb --purge-tmp-volumes        >> /var/log/docker_janitor.log 2>&1
#
# 初回は必ず --dry-run で削除対象を確認すること。
#
# 動作要件: Ruby 2.7 以上(標準ライブラリのみ使用)、docker CLI

require 'optparse'
require 'json'
require 'open3'
require 'set'
require 'time'
require 'fileutils'
require 'tmpdir'
require 'shellwords'

Encoding.default_external = Encoding::UTF_8

module DockerJanitor
  SECONDS_PER_DAY = 86_400
  DEFAULT_DAYS = 30

  # ------------------------------------------------------------------
  # 設定値
  # ------------------------------------------------------------------
  Config = Struct.new(
    :image_days, :volume_days, :purge_tmp_volumes, :skip_prune,
    :dry_run, :observe_only, :verbose, :state_file,
    keyword_init: true
  )

  # ------------------------------------------------------------------
  # ログ出力 (標準出力)
  # ------------------------------------------------------------------
  class Log
    def initialize(io: $stdout, dry_run: false, verbose: false, clock: -> { Time.now })
      @io = io
      @dry_run = dry_run
      @verbose = verbose
      @clock = clock
      @io.sync = true if @io.respond_to?(:sync=)
    end

    def debug(message)
      write('DEBUG', message) if @verbose
    end

    def info(message)
      write('INFO', message)
    end

    def warn(message)
      write('WARN', message)
    end

    def error(message)
      write('ERROR', message)
    end

    private

    def write(level, message)
      tag = @dry_run ? '[DRY-RUN] ' : ''
      @io.puts("#{@clock.call.strftime('%Y-%m-%d %H:%M:%S')} [#{level}] #{tag}#{message}")
    end
  end

  # ------------------------------------------------------------------
  # 補助: 時刻パース / サイズ整形
  # ------------------------------------------------------------------
  module TimeParser
    def self.parse(text)
      return nil if text.nil? || text.to_s.empty?

      time = Time.parse(text.to_s)
      time.year > 1970 ? time : nil # "0001-01-01T00:00:00Z" 等のゼロ値は無効
    rescue ArgumentError
      nil
    end
  end

  module ByteFormatter
    UNITS = %w[B KB MB GB TB].freeze

    def self.format(bytes)
      return 'unknown' if bytes.nil?

      value = bytes.to_f
      unit = 0
      while value >= 1000 && unit < UNITS.size - 1
        value /= 1000
        unit += 1
      end
      unit.zero? ? "#{bytes}B" : Kernel.format('%.1f%s', value, UNITS[unit])
    end
  end

  # ------------------------------------------------------------------
  # コマンドライン引数
  # ------------------------------------------------------------------
  class CliParser
    class HelpRequested < StandardError; end
    class UsageError < StandardError; end

    def initialize(argv, default_state_file:)
      @argv = argv.dup
      @default_state_file = default_state_file
    end

    def parse
      options = { purge_tmp_volumes: false, skip_prune: false, dry_run: false,
                  observe_only: false, verbose: false, state_file: @default_state_file }
      days = { common: nil, image: nil, volume: nil }

      build_option_parser(options, days).parse!(@argv)
      unless @argv.empty?
        raise UsageError, "不明な引数: #{@argv.join(' ')}"
      end

      Config.new(
        image_days: resolve_days(days[:image], days[:common]),
        volume_days: resolve_days(days[:volume], days[:common]),
        **options
      )
    rescue OptionParser::ParseError => e
      raise UsageError, e.message
    end

    private

    def resolve_days(specific, common)
      value = specific || common || DEFAULT_DAYS
      raise UsageError, "日数は1以上の整数で指定してください: #{value}" if value < 1

      value
    end

    def build_option_parser(options, days)
      OptionParser.new do |o|
        o.banner = "Usage: #{File.basename($PROGRAM_NAME)} [options]"
        o.separator ''
        o.separator '削除条件:'
        o.on('--days N', Integer, "イメージ/ボリューム共通の未使用日数 (default: #{DEFAULT_DAYS})") { |v| days[:common] = v }
        o.on('--image-days N', Integer, 'イメージの未使用日数 (--days より優先)') { |v| days[:image] = v }
        o.on('--volume-days N', Integer, 'ボリュームの未使用日数 (--days より優先)') { |v| days[:volume] = v }
        o.on('--purge-tmp-volumes', '*_tmp ボリュームを、最終使用日に関係なく削除する (コンテナが使用中のものは除く)') { options[:purge_tmp_volumes] = true }
        o.separator ''
        o.separator '動作モード:'
        o.on('-n', '--dry-run', '何も削除せず、削除予定だけをログ出力する') { options[:dry_run] = true }
        o.on('--skip-prune', 'docker builder prune / docker system prune を実行しない') { options[:skip_prune] = true }
        o.on('--observe-only', '使用状況の記録だけを行い、削除はしない (短間隔の cron 向け)') { options[:observe_only] = true }
        o.on('--state-file PATH', "状態ファイルのパス (default: #{@default_state_file})") { |v| options[:state_file] = v }
        o.on('-v', '--verbose', '保持するリソースの判定など詳細をログ出力する') { options[:verbose] = true }
        o.on('-h', '--help', 'このヘルプを表示する') { raise HelpRequested, o.to_s }
      end
    end
  end

  # ------------------------------------------------------------------
  # 外部コマンド実行
  # ------------------------------------------------------------------
  class CommandError < StandardError; end

  CommandResult = Struct.new(:stdout, :stderr, :success)

  # 副作用のないコマンドも副作用のあるコマンドも、実際の実行はここだけが担う
  class ShellRunner
    def run(argv)
      stdout, stderr, status = Open3.capture3(*argv)
      CommandResult.new(stdout, stderr, status.success?)
    rescue SystemCallError => e
      raise CommandError, "コマンドを実行できません (#{argv.first}): #{e.message}"
    end
  end

  # 変更系コマンドの実行戦略。本番用と DRY-RUN 用が同じインターフェースを持つ
  class CommandExecutor
    def initialize(runner:, log:)
      @runner = runner
      @log = log
    end

    def execute(docker_args)
      argv = ['docker'] + docker_args
      @log.info("実行: #{Shellwords.join(argv)}")
      result = @runner.run(argv)
      log_output(result)
      result
    end

    private

    def log_output(result)
      result.stdout.to_s.each_line { |l| @log.debug("  #{l.chomp}") }
      return if result.success

      result.stderr.to_s.each_line { |l| @log.warn("  docker: #{l.chomp}") }
    end
  end

  class DryRunExecutor
    def initialize(log:)
      @log = log
    end

    def execute(docker_args)
      @log.info("実行予定(未実行): #{Shellwords.join(['docker'] + docker_args)}")
      CommandResult.new('', '', true)
    end
  end

  # ------------------------------------------------------------------
  # ドメインモデル
  # ------------------------------------------------------------------
  ImageInfo = Struct.new(:id, :tags, :size, :last_tag_time, keyword_init: true) do
    def dangling?
      tags.empty?
    end

    # docker image rm に渡す対象。タグ付きはタグ単位で外し、最後のタグで実体が消える
    def removal_targets
      dangling? ? [id] : tags
    end

    def display_name
      dangling? ? "<none> (#{id[0, 19]})" : tags.join(', ')
    end

    def description
      "image #{display_name} [#{ByteFormatter.format(size)}]"
    end
  end

  VolumeInfo = Struct.new(:name, :created_at, :mountpoint, keyword_init: true) do
    def tmp?
      name.end_with?('_tmp')
    end

    def anonymous?
      name.match?(/\A[0-9a-f]{64}\z/)
    end

    def description
      anonymous? ? "volume #{name[0, 12]}... (anonymous)" : "volume #{name}"
    end
  end

  Inventory = Struct.new(:images, :volumes)
  ContainerUsage = Struct.new(:image_ids, :volume_names)

  # ------------------------------------------------------------------
  # Docker への問い合わせ (読み取り専用)
  # ------------------------------------------------------------------
  class DockerQuery
    BATCH_SIZE = 100

    def initialize(runner:)
      @runner = runner
    end

    def ping!
      run(['version', '--format', '{{.Server.Version}}']).strip
    end

    def load_inventory
      Inventory.new(inspect_images(image_ids), inspect_volumes(volume_names))
    end

    # 停止中を含む全コンテナが参照しているイメージ ID とボリューム名
    def container_usage
      image_ids = Set.new
      volume_names = Set.new
      container_ids.each_slice(BATCH_SIZE) do |slice|
        JSON.parse(run(['container', 'inspect'] + slice)).each do |c|
          image_ids << c['Image']
          (c['Mounts'] || []).each do |m|
            volume_names << m['Name'] if m['Type'] == 'volume' && m['Name']
          end
        end
      end
      ContainerUsage.new(image_ids, volume_names)
    end

    def container_ids_using_volume(name)
      split_lines(run(['container', 'ls', '--all', '--quiet', '--no-trunc', '--filter', "volume=#{name}"]))
    end

    # prune 前のプレビュー用
    def stopped_containers
      split_lines(run(['container', 'ls', '--all', '--filter', 'status=exited', '--filter', 'status=created',
                       '--filter', 'status=dead', '--format', '{{.Names}} (image: {{.Image}}, {{.Status}})']))
    end

    def dangling_images
      split_lines(run(['image', 'ls', '--filter', 'dangling=true', '--format', '{{.ID}} ({{.Size}})']))
    end

    def disk_usage_summary
      split_lines(run(%w[system df]))
    end

    private

    def image_ids
      split_lines(run(%w[image ls --no-trunc --quiet])).uniq
    end

    def volume_names
      split_lines(run(%w[volume ls --quiet]))
    end

    def container_ids
      split_lines(run(%w[container ls --all --quiet --no-trunc]))
    end

    def inspect_images(ids)
      ids.each_slice(BATCH_SIZE).flat_map do |slice|
        JSON.parse(run(['image', 'inspect'] + slice)).map do |h|
          ImageInfo.new(
            id: h['Id'],
            tags: h['RepoTags'] || [],
            size: h['Size'],
            last_tag_time: TimeParser.parse(h.dig('Metadata', 'LastTagTime'))
          )
        end
      end
    end

    def inspect_volumes(names)
      names.each_slice(BATCH_SIZE).flat_map do |slice|
        JSON.parse(run(['volume', 'inspect'] + slice)).map do |h|
          VolumeInfo.new(name: h['Name'], created_at: TimeParser.parse(h['CreatedAt']), mountpoint: h['Mountpoint'])
        end
      end
    end

    def split_lines(text)
      text.to_s.split("\n").map(&:strip).reject(&:empty?)
    end

    def run(docker_args)
      argv = ['docker'] + docker_args
      result = @runner.run(argv)
      return result.stdout if result.success

      raise CommandError, "#{argv.first(3).join(' ')} が失敗しました: #{result.stderr.to_s.strip}"
    end
  end

  # ------------------------------------------------------------------
  # 状態ファイル (最終使用の観測記録)
  # ------------------------------------------------------------------
  class StateStore
    VERSION = 1

    def initialize(path:, log:)
      @path = path
      @log = log
      @data = empty_data
    end

    def load
      return unless File.exist?(@path)

      parsed = JSON.parse(File.read(@path))
      @data = parsed if parsed.is_a?(Hash) && parsed['version'] == VERSION
      @log.debug("状態ファイルを読み込みました: #{@path}")
    rescue JSON::ParserError, SystemCallError => e
      @log.warn("状態ファイルを読めないため空から開始します (#{@path}): #{e.message}")
      @data = empty_data
    end

    def save
      FileUtils.mkdir_p(File.dirname(@path))
      tmp = "#{@path}.#{Process.pid}.tmp"
      File.write(tmp, JSON.generate(@data))
      File.rename(tmp, @path)
      @log.debug("状態ファイルを保存しました: #{@path}")
    end

    def record_seen(kind, key, time)
      entry(kind, key, time)
    end

    def touch_in_use(kind, key, time)
      entry(kind, key, time)['last_in_use'] = time.iso8601
    end

    def first_seen(kind, key)
      TimeParser.parse(@data[kind.to_s].dig(key, 'first_seen'))
    end

    def last_in_use(kind, key)
      TimeParser.parse(@data[kind.to_s].dig(key, 'last_in_use'))
    end

    def forget(kind, key)
      @data[kind.to_s].delete(key)
    end

    def retain_only(kind, keys)
      keep = keys.to_set
      @data[kind.to_s].delete_if { |k, _| !keep.include?(k) }
    end

    private

    def entry(kind, key, time)
      @data[kind.to_s][key] ||= { 'first_seen' => time.iso8601 }
    end

    def empty_data
      { 'version' => VERSION, 'image' => {}, 'volume' => {} }
    end
  end

  # ------------------------------------------------------------------
  # 使用状況の観測と、最終使用日時の推定
  # ------------------------------------------------------------------
  class UsageObserver
    def initialize(state:, query:, clock:, log:)
      @state = state
      @query = query
      @clock = clock
      @log = log
    end

    # コンテナから参照されているものの最終使用時刻を「今」に更新する
    def observe_in_use
      now = @clock.call
      usage = @query.container_usage
      usage.image_ids.each { |id| @state.touch_in_use(:image, id, now) }
      usage.volume_names.each { |name| @state.touch_in_use(:volume, name, now) }
      @log.info("使用中を観測: image #{usage.image_ids.size} 件, volume #{usage.volume_names.size} 件")
    end

    # 存在するリソースを「初めて見た時刻」付きで登録し、消えたものを状態から外す
    def register(inventory)
      now = @clock.call
      inventory.images.each { |i| @state.record_seen(:image, i.id, now) }
      inventory.volumes.each { |v| @state.record_seen(:volume, v.name, now) }
      @state.retain_only(:image, inventory.images.map(&:id))
      @state.retain_only(:volume, inventory.volumes.map(&:name))
    end
  end

  LastUsed = Struct.new(:time, :source)

  class LastUsedResolver
    def initialize(state:, clock:)
      @state = state
      @clock = clock
    end

    # evidence: { 'ラベル' => Time or nil }
    def resolve(kind, key, evidence = {})
      candidates = evidence.dup
      observed = @state.last_in_use(kind, key)
      candidates['observed_in_use'] = observed if observed
      candidates.delete_if { |_, t| t.nil? }

      if candidates.empty?
        return LastUsed.new(@state.first_seen(kind, key) || @clock.call, 'first_seen')
      end

      source, time = candidates.max_by { |_, t| t }
      LastUsed.new(time, source)
    end

    def forget(kind, key)
      @state.forget(kind, key)
    end
  end

  class AgePolicy
    def initialize(days:, clock:)
      @days = days
      @clock = clock
    end

    attr_reader :days

    def expired?(time)
      (@clock.call - time) >= @days * SECONDS_PER_DAY
    end

    def age_days(time)
      ((@clock.call - time) / SECONDS_PER_DAY).floor
    end
  end

  # ------------------------------------------------------------------
  # お掃除タスク
  # ------------------------------------------------------------------
  TaskResult = Struct.new(:name, :failed)

  # リソース削除の共通手順 (Template Method)。
  #   判定 -> 使用中の再確認 -> 削除内容のログ -> 削除
  class ResourceCleaner
    Decision = Struct.new(:delete, :reason) do
      def delete?
        delete
      end
    end

    Stats = Struct.new(:examined, :deleted, :kept, :skipped_in_use, :failed)

    def initialize(resources:, query:, executor:, resolver:, policy:, log:)
      @resources = resources
      @query = query
      @executor = executor
      @resolver = resolver
      @policy = policy
      @log = log
    end

    def name
      label
    end

    def call
      @log.info("== #{label}: 開始 (#{@resources.size} 件を確認) ==")
      stats = Stats.new(@resources.size, 0, 0, 0, 0)
      @resources.each { |resource| process(resource, stats) }
      @log.info("== #{label}: 完了 (削除 #{stats.deleted}, 保持 #{stats.kept}, " \
                "使用中のためスキップ #{stats.skipped_in_use}, 失敗 #{stats.failed}) ==")
      TaskResult.new(label, stats.failed)
    end

    private

    def process(resource, stats)
      decision = decide(resource)
      unless decision.delete?
        stats.kept += 1
        @log.debug("保持: #{resource.description} - #{decision.reason}")
        return
      end

      if in_use?(resource)
        stats.skipped_in_use += 1
        @log.warn("スキップ(使用中): #{resource.description}")
        return
      end

      @log.info("削除対象: #{resource.description} - #{decision.reason}")
      if remove(resource)
        stats.deleted += 1
        forget(resource)
      else
        stats.failed += 1
        @log.error("削除に失敗: #{resource.description}")
      end
    rescue CommandError => e
      stats.failed += 1
      @log.error("安全のため削除を見送ります (#{resource.description}): #{e.message}")
    end

    def expiry_decision(last_used)
      age = @policy.age_days(last_used.time)
      reason = "最終使用 #{last_used.time.strftime('%Y-%m-%d')} (#{age}日前, 根拠: #{last_used.source})"
      if @policy.expired?(last_used.time)
        Decision.new(true, "#{reason} >= #{@policy.days}日")
      else
        Decision.new(false, "#{reason} < #{@policy.days}日")
      end
    end

    def label
      raise NotImplementedError
    end

    def decide(_resource)
      raise NotImplementedError
    end

    def in_use?(_resource)
      raise NotImplementedError
    end

    def remove(_resource)
      raise NotImplementedError
    end

    def forget(_resource)
      raise NotImplementedError
    end
  end

  class ImageCleaner < ResourceCleaner
    private

    def label
      "docker image (#{@policy.days}日以上未使用)"
    end

    def decide(image)
      last_used = @resolver.resolve(:image, image.id, 'last_tag_time' => image.last_tag_time)
      expiry_decision(last_used)
    end

    # 削除直前に最新のコンテナ状況で再確認する
    def in_use?(image)
      @query.container_usage.image_ids.include?(image.id)
    end

    # docker 側でも使用中イメージの削除は拒否される (-f は使わない)
    def remove(image)
      image.removal_targets.map { |target| @executor.execute(['image', 'rm', target]).success }.all?
    end

    def forget(image)
      @resolver.forget(:image, image.id)
    end
  end

  class VolumeCleaner < ResourceCleaner
    def initialize(purge_tmp:, **rest)
      super(**rest)
      @purge_tmp = purge_tmp
    end

    private

    def label
      "docker volume (#{@policy.days}日以上未使用#{@purge_tmp ? ', *_tmp も強制削除' : ''})"
    end

    def decide(volume)
      if @purge_tmp && volume.tmp?
        return Decision.new(true, '*_tmp ボリュームの強制削除が指定されています (--purge-tmp-volumes)')
      end

      evidence = { 'created_at' => volume.created_at, 'dir_mtime' => safe_mtime(volume.mountpoint) }
      expiry_decision(@resolver.resolve(:volume, volume.name, evidence))
    end

    def in_use?(volume)
      !@query.container_ids_using_volume(volume.name).empty?
    end

    def remove(volume)
      @executor.execute(['volume', 'rm', volume.name]).success
    end

    def forget(volume)
      @resolver.forget(:volume, volume.name)
    end

    # /var/lib/docker 配下は root 以外は読めないことがあるため、失敗しても無視する
    def safe_mtime(path)
      path && File.mtime(path)
    rescue SystemCallError
      nil
    end
  end

  # docker builder prune / docker system prune の共通処理
  class PruneTask
    def initialize(query:, executor:, log:)
      @query = query
      @executor = executor
      @log = log
    end

    def call
      @log.info("== #{name}: 開始 ==")
      preview_lines.each { |line| @log.info("  削除対象: #{line}") }
      result = @executor.execute(docker_args)
      @log.error("#{name} が失敗しました") unless result.success
      @log.info("== #{name}: 完了 ==")
      TaskResult.new(name, result.success ? 0 : 1)
    rescue CommandError => e
      @log.error("#{name}: #{e.message}")
      TaskResult.new(name, 1)
    end

    private

    def name
      raise NotImplementedError
    end

    def docker_args
      raise NotImplementedError
    end

    def preview_lines
      []
    end
  end

  class BuilderPruneTask < PruneTask
    def name
      'docker builder prune'
    end

    private

    def docker_args
      %w[builder prune --force]
    end

    # docker system df の出力のうち、builder prune が対象とする Build Cache の行だけを表示する
    def preview_lines
      lines = @query.disk_usage_summary
      cache = lines.find { |l| l.start_with?('Build Cache') }
      return ['ビルドキャッシュ (情報を取得できませんでした)'] unless cache

      ['未使用のビルドキャッシュ (docker system df より)', "  #{lines.first}", "  #{cache}"]
    end
  end

  class SystemPruneTask < PruneTask
    def name
      'docker system prune'
    end

    private

    def docker_args
      %w[system prune --force]
    end

    def preview_lines
      lines = @query.stopped_containers.map { |c| "停止中コンテナ #{c}" }
      lines += @query.dangling_images.map { |i| "dangling イメージ #{i}" }
      lines << '未使用ネットワーク (ある場合)'
      lines
    end
  end

  # ------------------------------------------------------------------
  # 多重起動の防止
  # ------------------------------------------------------------------
  class ProcessLock
    class AlreadyLocked < StandardError; end

    def initialize(path)
      @path = path
    end

    def synchronize
      FileUtils.mkdir_p(File.dirname(@path))
      File.open(@path, File::RDWR | File::CREAT, 0o644) do |f|
        raise AlreadyLocked, "別のプロセスが実行中です (#{@path})" unless f.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end
  end

  # ------------------------------------------------------------------
  # アプリケーション: オブジェクトの組み立てと実行順序
  # ------------------------------------------------------------------
  class Application
    def initialize(argv)
      @argv = argv
    end

    def run
      config = CliParser.new(@argv, default_state_file: default_state_file).parse
      log = Log.new(dry_run: config.dry_run, verbose: config.verbose)
      execute(config, log)
    rescue CliParser::HelpRequested => e
      puts e.message
      0
    rescue CliParser::UsageError => e
      warn "引数エラー: #{e.message}"
      2
    end

    private

    def execute(config, log)
      ProcessLock.new("#{config.state_file}.lock").synchronize { return perform(config, log) }
    rescue ProcessLock::AlreadyLocked => e
      log.warn("#{e.message} - 今回の実行をスキップします")
      0
    rescue CommandError => e
      log.error(e.message)
      1
    end

    def perform(config, log)
      clock = -> { Time.now }
      runner = ShellRunner.new
      query = DockerQuery.new(runner: runner)
      state = StateStore.new(path: config.state_file, log: log)
      observer = UsageObserver.new(state: state, query: query, clock: clock, log: log)

      log.info("開始 (image: #{config.image_days}日, volume: #{config.volume_days}日" \
               "#{config.observe_only ? ', observe-only' : ''}#{config.dry_run ? ', dry-run' : ''})")
      log.info("docker server #{query.ping!}")

      state.load
      observer.observe_in_use

      if config.observe_only
        state.save unless config.dry_run
        return 0
      end

      log.info('イメージとボリュームの一覧を取得しています...')
      inventory = query.load_inventory
      log.info("image #{inventory.images.size} 件, volume #{inventory.volumes.size} 件")
      observer.register(inventory)

      tasks = build_tasks(config, log, query, state, inventory, clock)
      failures = run_tasks(tasks, log)

      state.save unless config.dry_run
      log.info(failures.zero? ? '正常終了' : "終了 (失敗 #{failures} 件)")
      failures.zero? ? 0 : 1
    end

    def build_tasks(config, log, query, state, inventory, clock)
      executor = config.dry_run ? DryRunExecutor.new(log: log) : CommandExecutor.new(runner: ShellRunner.new, log: log)
      resolver = LastUsedResolver.new(state: state, clock: clock)

      tasks = [
        ImageCleaner.new(resources: inventory.images, query: query, executor: executor, resolver: resolver,
                         policy: AgePolicy.new(days: config.image_days, clock: clock), log: log),
        VolumeCleaner.new(resources: inventory.volumes, query: query, executor: executor, resolver: resolver,
                          policy: AgePolicy.new(days: config.volume_days, clock: clock), log: log,
                          purge_tmp: config.purge_tmp_volumes)
      ]
      unless config.skip_prune
        tasks << BuilderPruneTask.new(query: query, executor: executor, log: log)
        tasks << SystemPruneTask.new(query: query, executor: executor, log: log)
      end
      tasks
    end

    def run_tasks(tasks, log)
      tasks.sum do |task|
        begin
          task.call.failed
        rescue CommandError => e
          log.error("#{task.name}: #{e.message}")
          1
        end
      end
    end

    def default_state_file
      home = begin
        Dir.home
      rescue ArgumentError
        Dir.tmpdir
      end
      File.join(home, '.docker_janitor', 'state.json')
    end
  end
end

exit(DockerJanitor::Application.new(ARGV).run) if $PROGRAM_NAME == __FILE__
