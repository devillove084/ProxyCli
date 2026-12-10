#!/usr/bin/ruby
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'rubygems/version'
require 'timeout'
require 'tmpdir'
require 'zlib'

class UpdateError < StandardError; end

class MihomoUpdate
  RELEASES = 'https://api.github.com/repos/MetaCubeX/mihomo/releases/latest'
  ASSETS = 'https://github.com/MetaCubeX/mihomo/releases/download/'
  PROXY = ['--proxy', 'http://127.0.0.1:17890', '--noproxy', ''].freeze
  TAG = /\Av\d+\.\d+\.\d+\z/
  APPROVAL_REQUIRED = 3

  def initialize(home, executable)
    @home = home
    @executable = executable
    @downloads = File.join(home, 'core-updates')
  end

  def run(apply: false)
    File.open(File.join(@home, 'core-update.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      current = version(@executable)
      release = JSON.parse(fetch(RELEASES))
      latest = release.fetch('tag_name')
      raise UpdateError, '官方发布标签无效' unless latest.match?(TAG)
      if Gem::Version.new(latest.delete_prefix('v')) <= Gem::Version.new(current.delete_prefix('v'))
        puts "官方内核无需更新：当前 #{current}，上游 #{latest}。"
        return 0
      end
      candidate = stage(release)
      unless apply || command('/usr/sbin/spctl', '--assess', '--type', 'execute', candidate).last.success?
        puts "已下载并校验 #{latest}，等待 macOS 批准：core-updates/#{latest}/mihomo"
        puts '现有内核不变。批准该文件后，可运行 update.rb --apply。'
        return APPROVAL_REQUIRED
      end
      promote(candidate, current, latest)
    end
    0
  end

  def stage(release)
    tag = release.fetch('tag_name')
    raise UpdateError, '官方发布标签无效' unless tag.match?(TAG)
    arch = {'arm64' => 'arm64', 'x86_64' => 'amd64'}.fetch(command('/usr/bin/uname', '-m').first.strip)
    name = "mihomo-darwin-#{arch}-#{tag}.gz"
    asset = release.fetch('assets').find { |item| item['name'] == name }
    url = "#{ASSETS}#{tag}/#{name}"
    digest = asset && asset['digest'].to_s[/\Asha256:([0-9a-f]{64})\z/, 1]
    raise UpdateError, '官方 macOS 发行包缺少有效的 SHA-256' unless digest && asset['browser_download_url'] == url
    target = File.join(@downloads, tag)
    candidate = File.join(target, 'mihomo')
    if File.directory?(target)
      record = JSON.parse(File.read(File.join(target, 'digests.json')))
      unless record['archive'] == digest && Digest::SHA256.file(candidate).hexdigest == record['binary']
        raise UpdateError, '已暂存内核与校验记录不一致；未替换运行内核'
      end
      return candidate
    end
    FileUtils.mkdir_p(@downloads, mode: 0o700)
    Dir.mktmpdir('.download-', @downloads) do |tmp|
      archive = File.join(tmp, name)
      fetch(url, output: archive)
      unless File.size(archive) == asset['size'] && Digest::SHA256.file(archive).hexdigest == digest
        raise UpdateError, '下载文件 SHA-256 或大小不匹配；未安装'
      end
      prepared = File.join(tmp, 'prepared')
      Dir.mkdir(prepared, 0o700)
      path = File.join(prepared, 'mihomo')
      File.open(path, 'wb', 0o700) { |out| Zlib::GzipReader.open(archive) { |input| IO.copy_stream(input, out) } }
      must('/usr/bin/codesign', '--verify', '--strict', path)
      must('/usr/bin/xattr', '-w', 'com.apple.quarantine', "0081;#{Time.now.to_i.to_s(16)};ProxyCli;", path)
      File.write(File.join(prepared, 'digests.json'), JSON.generate('archive' => digest, 'binary' => Digest::SHA256.file(path).hexdigest))
      File.rename(prepared, target)
    end
    candidate
  end

  private

  def promote(candidate, current, latest)
    raise UpdateError, '待更新文件未通过系统执行检查' unless version(candidate) == latest
    label = "gui/#{Process.uid}/local.mihomo.core"
    must('/bin/launchctl', 'print', label)
    File.open(File.join(@home, 'refresh.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      config, status = command(candidate, '-t', '-config', '', '-d', @home, '-f', File.join(@home, 'config.yaml'))
      raise UpdateError, '新版未通过现有配置校验；未安装' unless status.success? && config.include?('test is successful')
      Dir.mktmpdir('.mihomo-update-', File.dirname(@executable)) do |tmp|
        previous = File.join(@downloads, 'last-good-mihomo')
        next_executable = File.join(tmp, 'next')
        backup = File.join(tmp, 'previous')
        File.link(@executable, backup)
        File.rename(backup, previous)
        File.link(candidate, next_executable)
        File.rename(next_executable, @executable)
        applied = false
        restarting = false
        begin
          raise UpdateError, '安装路径上的新版未获准执行' unless version(@executable) == latest
          restarting = true
          must('/bin/launchctl', 'kickstart', '-k', label)
          raise UpdateError, '新版未通过启动检查' unless ready?(latest)
          must('/usr/bin/curl', '-q', *PROXY, '--proto', '=https', '--head', '--fail', '--silent',
               '--max-time', '8', '--output', '/dev/null', 'https://api.github.com/')
          applied = true
        ensure
          unless applied
            begin
              File.link(previous, next_executable)
              File.rename(next_executable, @executable)
            rescue SystemCallError
              raise UpdateError, "无法恢复安装路径；旧内核保留在 #{previous}"
            end
            if restarting && !controller_version?(current)
              must('/bin/launchctl', 'kickstart', '-k', label)
              raise UpdateError, '旧文件已恢复，但旧进程未通过启动检查' unless ready?(current)
            end
            warn '已恢复先前内核文件。'
          end
        end
      end
    end
    puts "已更新官方内核 #{current} → #{latest}；版本和 HTTPS 检查均通过。"
  end

  def ready?(expected)
    10.times.any? do
      sleep 0.3
      controller_version?(expected)
    end
  end

  def controller_version?(expected)
    result, status = command('/usr/bin/curl', '-q', '--noproxy', '*', '--unix-socket', File.join(@home, 'mihomo.sock'),
                             '--fail', '--silent', '--max-time', '1', 'http://localhost/version')
    status.success? && JSON.parse(result)['version'] == expected
  rescue JSON::ParserError
    false
  end

  def fetch(url, output: nil)
    args = ['/usr/bin/curl', '-q', *PROXY, '--proto', '=https', '--proto-redir', '=https', '--location',
            '--fail', '--silent', '--max-time', '40', '--max-filesize', '83886080']
    args.concat(['--output', output]) if output
    must(*args, url, deadline: 45)
  end

  def version(path)
    value = must(path, '-v').split.find { |field| field.match?(TAG) }
    raise UpdateError, '无法确认内核版本' unless value
    value
  end

  def must(*args, deadline: 12)
    output, status = command(*args, deadline: deadline)
    raise UpdateError, "#{File.basename(args.first)} 执行失败（#{status.exitstatus || status.termsig}）" unless status.success?
    output
  end

  def command(*args, deadline: 12)
    Open3.popen2e(*args) do |stdin, output, wait|
      stdin.close
      Timeout.timeout(deadline) { [output.read, wait.value] }
    rescue Timeout::Error
      Process.kill('TERM', wait.pid) rescue Errno::ESRCH
      unless wait.join(1)
        Process.kill('KILL', wait.pid) rescue Errno::ESRCH
        wait.join
      end
      raise UpdateError, "#{File.basename(args.first)} 执行超时"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  begin
    raise UpdateError, '用法：update.rb [--apply]' unless ARGV.empty? || ARGV == ['--apply']
    exit MihomoUpdate.new(File.dirname(File.realpath(__FILE__)), File.expand_path('~/.local/bin/mihomo')).run(apply: !ARGV.empty?)
  rescue UpdateError => e
    warn e.message
    exit 1
  rescue StandardError => e
    warn "内核更新中止：#{e.class}"
    exit 1
  end
end
