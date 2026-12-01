#!/usr/bin/env ruby
# frozen_string_literal: true

# install.rb - docker_janitor.rb を cron で定期実行するための簡易インストーラ
#
# /etc/cron.d/docker-janitor を作成する。root で実行すること。
#
#   sudo ruby install.rb
#   sudo ruby install.rb --script /opt/docker_janitor.rb
#
# 作成される cron の内容:
#   * 毎日 03:30        ... docker_janitor.rb
#   * 毎月 1 日 02:00   ... docker_janitor.rb --purge-tmp-volumes (*_tmp ボリュームの強制削除)
#   * 起動直後に 0〜1800 秒のランダムな時間 (shuf) だけ待ってから実行する。
#     複数の VM で一斉に実行されて負荷が集中するのを避けるため。
#   * 出力は logger -t docker-janitor で syslog に送る (ログローテーションは syslog 任せ)
#
# 動作要件: Ruby 2.7 以上 (標準ライブラリのみ)、shuf、logger

require 'optparse'
require 'rbconfig'
require 'shellwords'

# cron 等の LANG=C 環境でも、日本語を含む内容を正しく扱う
Encoding.default_external = Encoding::UTF_8

module DockerJanitorInstaller
  DEFAULT_DEST = '/etc/cron.d/docker-janitor'
  SYSLOG_TAG = 'docker-janitor'
  MAX_SLEEP_SECONDS = 1800

  Options = Struct.new(:dest, :script, :ruby, :yes, keyword_init: true)
  CronJob = Struct.new(:description, :schedule, :args)

  class InstallError < StandardError; end

  # ------------------------------------------------------------------
  # コマンドライン引数
  # ------------------------------------------------------------------
  class CliParser
    def initialize(argv)
      @argv = argv.dup
    end

    def parse
      options = Options.new(dest: DEFAULT_DEST,
                            script: File.expand_path('docker_janitor.rb', __dir__),
                            ruby: RbConfig.ruby,
                            yes: false)
      parser = OptionParser.new do |o|
        o.banner = "Usage: sudo #{File.basename($PROGRAM_NAME)} [options]"
        o.on('--script PATH', "docker_janitor.rb のパス (default: #{options.script})") { |v| options.script = File.expand_path(v) }
        o.on('--ruby PATH', "cron から使う ruby のパス (default: #{options.ruby})") { |v| options.ruby = v }
        o.on('--dest PATH', "作成する cron ファイル (default: #{DEFAULT_DEST})") { |v| options.dest = v }
        o.on('-y', '--yes', '既存ファイルがあっても確認せずに上書きする') { options.yes = true }
        o.on('-h', '--help', 'このヘルプを表示する') do
          puts o
          exit 0
        end
      end
      parser.parse!(@argv)
      raise OptionParser::ParseError, "不明な引数: #{@argv.join(' ')}" unless @argv.empty?

      options
    end
  end

  # ------------------------------------------------------------------
  # cron ファイルの内容を組み立てる
  # ------------------------------------------------------------------
  class CronFile
    def initialize(ruby:, script:, tag: SYSLOG_TAG, max_sleep: MAX_SLEEP_SECONDS)
      @ruby = ruby
      @script = script
      @tag = tag
      @max_sleep = max_sleep
    end

    def to_s
      lines = header
      jobs.each do |job|
        lines << ''
        lines << "# #{job.description}"
        lines << "#{job.schedule} root #{command(job.args)}"
      end
      lines.join("\n") + "\n"
    end

    private

    def jobs
      [
        CronJob.new('毎月 1 日 02:00: *_tmp ボリュームも、最終使用日に関係なく削除する', '0 2 1 * *', ['--purge-tmp-volumes']),
        CronJob.new('毎日 03:30: 30 日以上使われていないイメージ・ボリュームを削除する', '30 3 * * *', [])
      ]
    end

    def header
      [
        '# docker-janitor の定期実行 (install.rb で生成)',
        '# 起動直後に 0〜%d 秒のランダムな時間だけ待ってから実行する (複数 VM の負荷集中を避けるため)。' % @max_sleep,
        "# 出力は logger で syslog に送る。確認: journalctl -t #{@tag}  または  grep #{@tag} /var/log/syslog",
        'SHELL=/bin/sh',
        'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
      ]
    end

    def command(args)
      run = Shellwords.join([@ruby, @script] + args + ['--no-timestamp'])
      "sleep $(shuf -i 0-#{@max_sleep} -n 1) && #{run} 2>&1 | logger -t #{@tag}"
    end
  end

  # ------------------------------------------------------------------
  # 上書き確認
  # ------------------------------------------------------------------
  class Prompter
    def initialize(input: $stdin, output: $stdout)
      @input = input
      @output = output
    end

    def confirm(question)
      return false unless @input.tty?

      @output.print("#{question} [y/N] ")
      answer = @input.gets
      !answer.nil? && answer.strip.downcase.start_with?('y')
    end
  end

  # ------------------------------------------------------------------
  # インストーラ本体
  # ------------------------------------------------------------------
  class Installer
    REQUIRED_COMMANDS = %w[shuf logger].freeze

    def initialize(options, prompter: Prompter.new, out: $stdout, err: $stderr, root: -> { Process.uid.zero? })
      @options = options
      @prompter = prompter
      @out = out
      @err = err
      @root = root
    end

    def run
      return fail_with('root 権限が必要です。root で実行してください (例: sudo ruby install.rb)') unless @root.call

      validate!
      return 1 unless overwrite_allowed?

      write_cron_file(CronFile.new(ruby: @options.ruby, script: @options.script).to_s)
      print_summary
      0
    rescue InstallError => e
      fail_with(e.message)
    end

    private

    def fail_with(message)
      @err.puts("エラー: #{message}")
      1
    end

    def validate!
      raise InstallError, "docker_janitor.rb が見つかりません: #{@options.script} (--script で指定してください)" unless File.file?(@options.script)

      # cron は % を改行として扱うため、パスに含まれていると正しく動かない
      [@options.script, @options.ruby].each do |path|
        raise InstallError, "パスに % は使えません: #{path}" if path.include?('%')
      end
      raise InstallError, "ruby が見つかりません: #{@options.ruby}" unless File.executable?(@options.ruby)

      REQUIRED_COMMANDS.each do |cmd|
        raise InstallError, "#{cmd} コマンドが見つかりません (cron から実行できません)" unless command_exist?(cmd)
      end
      raise InstallError, "出力先のディレクトリがありません: #{File.dirname(@options.dest)}" unless File.directory?(File.dirname(@options.dest))
    end

    def command_exist?(name)
      ENV['PATH'].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
    end

    def overwrite_allowed?
      return true unless File.exist?(@options.dest)
      return true if @options.yes
      return true if @prompter.confirm("#{@options.dest} は既に存在します。上書きしますか?")

      @err.puts('上書きしませんでした。中止します (確認なしで上書きするには --yes を指定してください)。')
      false
    end

    # 一時ファイルに書いてから置き換える。一時ファイル名にはドットを含めるため cron には無視される
    def write_cron_file(content)
      tmp = "#{@options.dest}.tmp.#{Process.pid}"
      File.write(tmp, content)
      File.chmod(0o644, tmp)
      File.rename(tmp, @options.dest)
    ensure
      File.delete(tmp) if tmp && File.exist?(tmp)
    end

    def print_summary
      @out.puts("作成しました: #{@options.dest}")
      @out.puts
      @out.puts(File.read(@options.dest))
      @out.puts('次のステップ:')
      @out.puts("  1. 削除対象を確認する:  #{Shellwords.join([@options.ruby, @options.script, '--dry-run'])}")
      @out.puts("  2. ログを確認する:      journalctl -t #{SYSLOG_TAG}")
      @out.puts("  3. 止めたいとき:        rm #{@options.dest}")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = DockerJanitorInstaller::CliParser.new(ARGV).parse
  rescue OptionParser::ParseError => e
    warn "引数エラー: #{e.message}"
    exit 2
  end
  exit DockerJanitorInstaller::Installer.new(options).run
end
