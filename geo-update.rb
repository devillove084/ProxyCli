#!/usr/bin/ruby
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'tempfile'
require 'timeout'
require 'tmpdir'
require 'uri'
require 'yaml'

class GeoUpdateError < StandardError; end

class MihomoGeoUpdate
  TAG = 'latest'
  RELEASE = "https://api.github.com/repos/MetaCubeX/meta-rules-dat/releases/tags/#{TAG}"
  DOWNLOADS = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/#{TAG}/"
  CDN_HOSTS = %w[release-assets.githubusercontent.com objects.githubusercontent.com].freeze
  ASSETS = {'country.mmdb' => 'Country.mmdb', 'geosite.dat' => 'GeoSite.dat'}.freeze
  MAX_ASSET_BYTES = 80 * 1024 * 1024
  PROXY = ['--proxy', 'http://127.0.0.1:17890', '--noproxy', ''].freeze
  CURL = ['/usr/bin/curl', '-q', '--silent', '--fail'].freeze

  def initialize(home, executable)
    @home = home
    @executable = executable
    @service = "gui/#{Process.uid}/local.mihomo.core"
    @backups = File.join(home, 'geo-backup')
  end

  def run
    unless (File.stat(@home).mode & 0o077).zero?
      raise GeoUpdateError, 'Mihomo 状态目录须为私有目录。'
    end

    File.open(File.join(@home, 'refresh.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      Dir.mktmpdir('.geo-stage-', @home) do |stage|
        metadata = File.join(stage, 'release.json')
        download(RELEASE, metadata, 2 * 1024 * 1024)
        assets = release_assets(JSON.parse(File.binread(metadata)))
        check_installed
        if assets.all? { |name, (size, digest)| matches?(File.join(@home, ASSETS.fetch(name)), size, digest) }
          puts 'GeoSite / GeoIP 已是官方最新数据，无需重启。'
          return
        end

        assets.each do |name, (size, digest)|
          path = File.join(stage, ASSETS.fetch(name))
          download(DOWNLOADS + name, path, size, asset: true)
          raise GeoUpdateError, '地理数据 SHA-256 或大小不匹配；未安装。' unless matches?(path, size, digest)
          File.chmod(0o600, path)
        end
        validate(stage)
        promote(stage)
      end
    end
    puts 'GeoSite / GeoIP 已更新；Mihomo 已重启，Unix 控制器及代理 HTTPS 检查通过。'
  rescue JSON::ParserError
    raise GeoUpdateError, '官方地理数据发布信息无效；未安装。'
  end

  private

  def release_assets(release)
    unless release.is_a?(Hash) && release['tag_name'] == TAG && release['assets'].is_a?(Array)
      raise GeoUpdateError, '官方地理数据发布信息无效；未安装。'
    end
    ASSETS.keys.to_h do |name|
      asset = release['assets'].find { |item| item.is_a?(Hash) && item['name'] == name }
      digest = asset && asset['digest'].to_s[/\Asha256:([0-9a-f]{64})\z/, 1]
      size = asset && asset['size']
      unless digest && size.is_a?(Integer) && (1..MAX_ASSET_BYTES).cover?(size) && asset['browser_download_url'] == DOWNLOADS + name
        raise GeoUpdateError, '官方地理数据缺少有效的下载地址、SHA-256 或大小；未安装。'
      end
      [name, [size, digest]]
    end
  end

  def download(url, path, limit, asset: false)
    # The official asset URL redirects to GitHub's signed download CDN. Never follow another origin.
    2.times do |hop|
      response, status = command(*CURL, *PROXY, '--proto', '=https', '--connect-timeout', '6', '--max-time', '45',
                                 '--max-filesize', limit.to_s, '--output', path, '--write-out', "%{http_code}\n%{redirect_url}",
                                 '--config', '-', input: %(url = "#{url}"\n), deadline: 48)
      break unless status.success?
      code, destination = response.split("\n", 2)
      return if code == '200'
      break unless asset && hop.zero? && code.match?(/\A30[1278]\z/) && destination

      redirect = URI.parse(destination)
      break unless redirect.is_a?(URI::HTTPS) && CDN_HOSTS.include?(redirect.host) && redirect.port == 443 && !redirect.userinfo
      url = destination
    end
    raise GeoUpdateError, '通过 CLI 代理下载官方地理数据失败；未安装。'
  rescue URI::InvalidURIError
    raise GeoUpdateError, '官方地理数据下载的重定向无效；未安装。'
  end

  def matches?(path, size, digest)
    File.size(path) == size && Digest::SHA256.file(path).hexdigest == digest
  end

  def check_installed
    ASSETS.each_value do |name|
      path = File.join(@home, name)
      unless !File.symlink?(path) && File.file?(path) && File.size?(path)
        raise GeoUpdateError, '需要预装可回退的 GeoSite.dat 和 Country.mmdb；未安装。'
      end
    end
  end

  def validate(stage)
    config = YAML.safe_load(File.binread(File.join(@home, 'config.yaml')), aliases: true)
    unless config.is_a?(Hash) && config['mode'] == 'rule' && config['geodata-mode'] == false && config['geo-auto-update'] == false
      raise GeoUpdateError, '当前配置必须使用规则模式和 Country.mmdb，并关闭内置地理数据更新；未安装。'
    end

    rules = Array(config['rules']).map { |rule| rule.split(',').map!(&:strip) }.take_while { |fields| fields[0] != 'MATCH' }
    cn_site = rules.find { |type, country| type == 'GEOSITE' && country&.casecmp?('cn') }
    cn_ip = rules.find { |type, country, _target, *options| type == 'GEOIP' && country&.casecmp?('cn') && !options.include?('src') }
    foreign = rules.find { |type, country| type == 'GEOSITE' && country&.casecmp?('geolocation-!cn') }
    unless cn_site && cn_site[2] == 'DIRECT' && cn_ip && cn_ip[2] == 'DIRECT' && foreign
      raise GeoUpdateError, '当前配置缺少所需 GeoSite 规则或中国 GeoIP 直连规则；未安装。'
    end

    # A corrupt candidate must fail validation, not trigger Mihomo's fallback downloads.
    config['geox-url'] = %w[geosite mmdb geoip asn].to_h { |key| [key, 'disabled:'] }
    env = ENV.keys.grep(/\ACLASH_/).to_h { |key| [key, nil] }
    Tempfile.create(['geo-check-', '.yaml'], stage) do |file|
      file.write(YAML.dump(config))
      file.flush
      output, status = command(env, @executable, '-t', '-config', '', '-d', stage, '-f', file.path, deadline: 30)
      unless status.success? && output.include?('test is successful')
        raise GeoUpdateError, '官方 Mihomo 未通过暂存地理数据及规则校验；未安装。'
      end
    end
  end

  def promote(stage)
    old_pid = running_pid
    version = controller_version
    unless old_pid && version && running_pid == old_pid
      raise GeoUpdateError, '无法确认官方 Mihomo 服务及其 Unix 控制器正在运行；未安装。'
    end

    FileUtils.mkdir_p(@backups, mode: 0o700)
    ASSETS.each_value do |name|
      live = File.join(@home, name)
      backup = File.join(stage, "previous-#{name}")
      if (File.stat(live).mode & 0o777) == 0o600
        File.link(live, backup)
      else
        File.open(backup, 'wb', 0o600) { |file| IO.copy_stream(live, file) }
      end
      File.rename(backup, File.join(@backups, name))
    end

    applied = false
    begin
      ASSETS.each_value { |name| File.rename(File.join(stage, name), File.join(@home, name)) }
      restart!(old_pid, version)
      applied = true
    ensure
      rollback(stage, version) unless applied
    end
  end

  def rollback(stage, version)
    restored = ASSETS.values.map do |name|
      temporary = File.join(stage, "restore-#{name}")
      File.link(File.join(@backups, name), temporary)
      File.rename(temporary, File.join(@home, name))
      true
    rescue SystemCallError
      false
    end
    unless restored.all?
      raise GeoUpdateError, '无法完整还原旧地理数据；两份备份保留在 geo-backup 目录。'
    end

    begin
      restart!(running_pid, version)
    rescue GeoUpdateError, SystemCallError
      raise GeoUpdateError, '已还原旧地理数据，但无法确认旧版本数据重启后可用。'
    end
    warn '已还原旧地理数据；Mihomo 已重启并通过检查。'
  end

  def restart!(old_pid, version)
    _, status = command('/bin/launchctl', 'kickstart', '-k', @service)
    raise GeoUpdateError, 'Mihomo 重启命令失败。' unless status.success?

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
    loop do
      pid = running_pid
      if pid && pid != old_pid && controller_version == version && proxy_https? && running_pid == pid
        return
      end
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.3
    end
    raise GeoUpdateError, 'Mihomo 新进程、Unix 控制器或代理 HTTPS 检查未通过。'
  end

  def running_pid
    output, status = command('/bin/launchctl', 'print', @service, deadline: 4)
    status.success? ? output[/^[ \t]*pid = ([1-9]\d*)[ \t]*$/, 1] : nil
  rescue GeoUpdateError
    nil
  end

  def controller_version
    output, status = command(*CURL, '--noproxy', '*', '--unix-socket', File.join(@home, 'mihomo.sock'),
                             '--max-time', '1', 'http://localhost/version')
    return unless status.success?

    data = JSON.parse(output)
    version = data['version'] if data.is_a?(Hash)
    version if version.is_a?(String) && !version.empty?
  rescue JSON::ParserError
    nil
  end

  def proxy_https?
    code, status = command(*CURL, *PROXY, '--proto', '=https', '--head', '--max-time', '8',
                           '--output', File::NULL, '--write-out', '%{http_code}', 'https://api.github.com/')
    status.success? && code.match?(/\A2\d\d\z/)
  end

  def command(*args, deadline: 12, input: nil)
    Open3.popen2(*args, err: File::NULL) do |stdin, output, wait|
      Timeout.timeout(deadline) do
        stdin.write(input) if input
        stdin.close
        [output.read, wait.value]
      end
    rescue Timeout::Error
      Process.kill('TERM', wait.pid) rescue Errno::ESRCH
      unless wait.join(1)
        Process.kill('KILL', wait.pid) rescue Errno::ESRCH
        wait.join
      end
      raise GeoUpdateError, '地理数据更新所需的命令执行超时。'
    end
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  begin
    raise GeoUpdateError, '用法：geo-update.rb（不带参数）' unless ARGV.empty?
    MihomoGeoUpdate.new(File.dirname(File.realpath(__FILE__)), File.expand_path('~/.local/bin/mihomo')).run
  rescue GeoUpdateError => e
    warn e.message
    exit 1
  rescue StandardError => e
    warn "地理数据更新中止：#{e.class}"
    exit 1
  end
end
