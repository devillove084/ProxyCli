#!/usr/bin/ruby
require 'uri'
require 'json'
require 'yaml'
require 'socket'
require 'timeout'
require 'tmpdir'
require_relative 'route'

AUTH = /订阅专用节点(?:\s*(\d+))?/
SINGAPORE = /新加坡|新嘉坡|Singapore|🇸🇬|\bSG\b/i
USER_AGENT = 'clash-verge/v2.5.10'
DIRECT_RULES = %w[
  DOMAIN-SUFFIX,local,DIRECT
  DOMAIN-SUFFIX,localhost,DIRECT
  DOMAIN-SUFFIX,ip6-localhost,DIRECT
  DOMAIN-SUFFIX,ip6-loopback,DIRECT
  DOMAIN-SUFFIX,home.arpa,DIRECT
  GEOIP,LAN,DIRECT
  IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
  IP-CIDR,198.18.0.0/16,DIRECT,no-resolve
  GEOSITE,cn,DIRECT
  GEOIP,CN,DIRECT
].freeze
NON_CN = /\A(?:geolocation-!cn|geoip-!cn|non-cn)\z/i
DOMESTIC_TEST = /(?:GEOSITE,CN|GEOIP,CN(?:,NO-RESOLVE)?)/i

PROBE_URL = 'https://www.gstatic.com/generate_204'

class IntakeError < StandardError; end

def standalone_nodes(profile)
  Array(profile['proxies']).select do |node|
    node.is_a?(Hash) && node['name'].is_a?(String) && node['server'].is_a?(String) &&
      !node['server'].empty? && !node['server'].match?(/\A(?:localhost\.?|127\.|::1|0\.0\.0\.0)/i) &&
      (1..65_535).cover?(node['port'].to_i) && node.fetch('dialer-proxy', '').to_s.empty?
  end
end

def verification_node(profile)
  standalone_nodes(profile).find { |node| %w[02 2].include?(node['name'][AUTH, 1]) }
end

def singapore_selection(profile)
  by_name = {}
  standalone_nodes(profile).each do |node|
    name = node.fetch('name')
    by_name[name] = node if name.match?(SINGAPORE) && !name.match?(AUTH)
  end
  Array(profile['proxy-groups']).each_with_index do |group, index|
    next unless group['type'] == 'select'
    nodes = Array(group['proxies']).each_with_object([]) { |name, found| found << by_name[name] if by_name.key?(name) }
    return [index, nodes] unless nodes.empty?
  end
  raise IntakeError, '订阅的 SELECT 分组不含可用的新加坡节点；现有配置未改动'
end

def mihomo_env
  ENV.keys.grep(/\ACLASH_/).map { |key| [key, nil] }.to_h
end

def parse_profile(path)
  profile = YAML.safe_load(File.read(path), aliases: true)
  raise IntakeError, '没有收到包含节点条目的 Clash YAML' unless profile.is_a?(Hash) && profile['proxies'].is_a?(Array)
  profile
end

def node_dns(home)
  path = File.join(home, 'node-dns.yaml')
  return unless File.file?(path)

  policy = YAML.safe_load(File.read(path), aliases: false)
  valid = policy.is_a?(Hash) && !policy.empty? && policy.all? do |host, urls|
    next false unless host.is_a?(String) && host.match?(/\A[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/i)

    servers = Array(urls)
    !servers.empty? && servers.all? do |url|
      uri = URI.parse(url) if url.is_a?(String)
      uri.is_a?(URI::HTTPS) && uri.host
    end
  end
  raise IntakeError, 'node-dns.yaml 需要节点域名到 HTTPS DNS 地址的映射' unless valid
  policy
rescue Psych::Exception, URI::InvalidURIError
  raise IntakeError, 'node-dns.yaml 格式无效；现有配置未改动'
end

def with_node_dns(dns, policy)
  # Mihomo ignores the per-node policy without a nonempty proxy-server-nameserver.
  config = { 'nameserver' => ['system'] }.merge(dns || {})
  config['enable'] = true
  config['proxy-server-nameserver'] = ['system'] if Array(config['proxy-server-nameserver']).empty?
  key = 'proxy-server-nameserver-policy'
  config[key] = (config[key] || {}).merge(policy)
  config
end

def fetch_profile(link, output, proxy = nil)
  command = ['/usr/bin/curl', '-q', '--config', '-', '--noproxy', proxy ? '' : '*', '--proto', '=https',
             '--proto-redir', '=https', '--location', '--max-redirs', '3', '--connect-timeout', '12', '--max-time', '60',
             '--max-filesize', '8388608', '--fail', '--silent', '--user-agent', USER_AGENT, '--output', output,
             '--write-out', '%{http_code} %{http_connect} %{ssl_verify_result} %{size_download}']
  command.concat(['--proxy', proxy]) if proxy
  report = IO.popen(command, 'r+', err: File::NULL) do |curl|
    curl.write("url = #{JSON.generate(link)}\n")
    curl.close_write
    curl.read
  end
  code = $?.exitstatus
  safe_report = report.match?(/\A\d{3} \d{3} \d+ \d+\z/) ? report : 'unknown'
  puts "Provider request HTTP/CONNECT/TLS verify/bytes: #{safe_report}; curl exit #{code}"
  raise IntakeError, '订阅请求没有成功；未覆盖原配置' unless code == 0 && report.start_with?('200 ')
  parse_profile(output)
end

def with_outbound(bin, node, policy = nil)
  Dir.mktmpdir('mihomo-provider-probe.') do |dir|
    port = TCPServer.open('127.0.0.1', 0) { |socket| socket.addr[1] }
    cfg = File.join(dir, 'config.yaml')
    log = File.join(dir, 'core.log')
    config = { 'mixed-port' => port, 'allow-lan' => false, 'bind-address' => '127.0.0.1',
               'mode' => 'rule', 'tun' => {'enable' => false},
               'proxies' => [node.merge('name' => 'PROVIDER-PROBE')], 'rules' => ['MATCH,PROVIDER-PROBE'] }
    config['dns'] = with_node_dns(nil, policy) if policy
    File.write(cfg, YAML.dump(config))
    pid = Process.spawn(mihomo_env, bin, '-d', dir, '-f', cfg, in: File::NULL, out: log, err: [:child, :out])
    reaped = false
    begin
      ready = 22.times.any? do
        sockets = IO.popen(['/usr/sbin/lsof', '-nP', '-a', '-p', pid.to_s, "-iTCP:#{port}", '-sTCP:LISTEN', '-Fn'], &:read)
        break true if sockets.lines.any? { |line| line.chomp == "n127.0.0.1:#{port}" }
        if Process.waitpid(pid, Process::WNOHANG)
          reaped = true
          break false
        end
        sleep 0.12
        false
      end
      raise IntakeError, '官方 Mihomo 没有建立独立的本机监听' unless ready
      yield "http://127.0.0.1:#{port}", log
    ensure
      unless reaped
        Process.kill('TERM', pid) rescue Errno::ESRCH
        begin
          Timeout.timeout(2) { Process.wait(pid) }
        rescue Timeout::Error
          Process.kill('KILL', pid) rescue Errno::ESRCH
          Process.wait(pid)
        end
      end
    end
  end
end

def probe_singapore(bin, node, policy)
  with_outbound(bin, node, policy) do |proxy, log|
    report = IO.popen(['/usr/bin/curl', '-q', '--proxy', proxy, '--noproxy', '', '--proto', '=https',
                      '--fail', '--silent', '--max-time', '15', '--output', '/dev/null', '--write-out',
                      '%{http_code} %{time_total}', PROBE_URL], err: File::NULL, &:read)
    code = $?.exitstatus
    safe_report = report.match?(/\A\d{3} \d+\.\d+\z/) ? report : 'unknown'
    puts "Singapore node probe HTTP/seconds: #{safe_report}; curl exit #{code}"
    used_node = File.read(log).include?('using PROVIDER-PROBE')
    puts "Singapore node used by official process: #{used_node}"
    code == 0 && report.start_with?('204 ') && used_node
  end
end

def local_rules(home, filename, target)
  path = File.join(home, filename)
  return [] unless File.file?(path)

  File.readlines(path, chomp: true).map(&:strip).reject { |line| line.empty? || line.start_with?('#') }.map do |line|
    fields = line.split(',').map!(&:strip)
    unless %w[DOMAIN DOMAIN-SUFFIX DOMAIN-KEYWORD IP-CIDR IP-CIDR6].include?(fields[0]) &&
           !fields[1].to_s.empty? && fields[2] == target && fields.drop(3).all? { |option| %w[no-resolve src].include?(option) }
      raise IntakeError, "#{filename} 只能包含明确的域名或 CIDR #{target} 规则"
    end
    fields.join(',')
  end
end

def replaced_rule?(rule)
  return true if DIRECT_RULES.include?(rule)

  type, payload, _target, *options = rule.split(',').map!(&:strip)
  case type&.upcase
  when 'MATCH'
    true
  when 'GEOIP'
    %w[CN LAN].include?(payload&.upcase) && !options.include?('src')
  when 'IP-CIDR', 'IP-CIDR6'
    %w[0.0.0.0/0 ::/0].include?(payload) && !options.include?('src')
  when 'GEOSITE'
    payload&.casecmp?('cn') || NON_CN.match?(payload)
  when 'RULE-SET'
    NON_CN.match?(payload)
  when 'NOT'
    # Only remove broad negations of the domestic rules, not arbitrary provider logic.
    rule.gsub(/\s+/, '').match?(/\ANOT,\(\((?:#{DOMESTIC_TEST}|OR,\(\(#{DOMESTIC_TEST}\),\(#{DOMESTIC_TEST}\)\))\)\),/i)
  end
end

def routed_rules(home, explicit, group)
  path = File.expand_path('../system-proxy-pac/domains.json', home)
  return DIRECT_RULES + explicit unless File.file?(path)

  domains = JSON.parse(File.read(path))
  unless domains.is_a?(Array) && !domains.empty? && domains.all? { |d| d.is_a?(String) && d.match?(/\A[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/) }
    raise IntakeError, 'system-pac 域名列表无效；现有配置未改动'
  end

  # A domestic CDN address must not turn a PAC-selected host into GEOIP,CN,DIRECT.
  # Move only rules confined to these suffixes, preserving subdomain policies and rejects.
  scoped = /\ADOMAIN(?:-SUFFIX)?,(?:[^,]*\.)?#{Regexp.union(domains)},/i
  priority, rest = explicit.partition { |rule| rule.match?(scoped) }
  covered = priority.grep(/\ADOMAIN-SUFFIX,/i).map { |rule| rule.split(',', 3)[1].downcase }
  (domains - covered).each { |domain| priority << "DOMAIN-SUFFIX,#{domain},#{group}" }
  priority + DIRECT_RULES + rest
end

def cli_config(profile, home, selected: nil)
  index, nodes = singapore_selection(profile)
  selected ||= nodes.first.fetch('name')
  unless nodes.any? { |node| node['name'] == selected }
    raise IntakeError, '已测试的新加坡节点不在主 SELECT 分组；现有配置未改动'
  end
  config = profile.dup
  %w[port socks-port redir-port tproxy-port listeners ss-config vmess-config tuic-server tunnels
     external-controller external-controller-tls external-controller-pipe external-doh-server
     external-ui external-ui-url external-ui-name secret].each { |key| config.delete(key) }
  config.merge!('mixed-port' => 17_890, 'allow-lan' => false, 'bind-address' => '127.0.0.1',
                'mode' => 'rule', 'tun' => {'enable' => false}, 'log-level' => 'warning',
                'find-process-mode' => 'strict', 'geodata-mode' => false,
                'geodata-loader' => 'memconservative', 'geo-auto-update' => false,
                'external-controller-unix' => File.join(home, 'mihomo.sock'))
  config['profile'] = (config['profile'] || {}).merge('store-selected' => true)
  if config['dns'].is_a?(Hash)
    config['dns'] = config['dns'].reject { |key, _| key == 'listen' }
  end
  groups = config.fetch('proxy-groups').dup
  group = groups.fetch(index)
  groups[index] = group.merge('default-selected' => selected,
                              'proxies' => [selected] + group.fetch('proxies').reject { |entry| entry == selected })
  config['proxy-groups'] = groups
  ProxyRoute.load(home)&.attach(config)
  local = local_rules(home, 'reject.rules', 'REJECT') + local_rules(home, 'direct.rules', 'DIRECT')
  explicit = Array(config['rules']).reject { |rule| local.include?(rule) || replaced_rule?(rule) }
  name = group.fetch('name')
  config['rules'] = local + routed_rules(home, explicit, name) + ["GEOSITE,geolocation-!cn,#{name}", 'MATCH,DIRECT']
  config
end

def check_geodata(home)
  files = Dir.children(home).select { |name| File.file?(File.join(home, name)) && File.size?(File.join(home, name)) }
  unless files.any? { |name| name.casecmp?('GeoSite.dat') } &&
         files.any? { |name| %w[country.mmdb geoip.metadb geoip.db].include?(name.downcase) }
    raise IntakeError, '需要在 Mihomo 配置目录预装 GeoSite.dat 和 Country.mmdb；现有配置未改动'
  end
end

def reload_config(home, path)
  command = ['/usr/bin/curl', '-q', '--unix-socket', File.join(home, 'mihomo.sock'), '--noproxy', '*',
             '--connect-timeout', '2', '--max-time', '30', '--silent', '--output', '/dev/null',
             '--write-out', '%{http_code}', '--request', 'PUT', '--header', 'Content-Type: application/json',
             '--data-binary', JSON.generate('path' => path), 'http://localhost/configs?force=true']
  status = IO.popen(command, err: File::NULL, &:read)
  result = $?.exitstatus
  return :applied if result == 0 && status == '204'
  return :rejected if result == 7 || (result == 0 && status.match?(/\A4\d\d\z/))
  :uncertain
end

def install_profile(profile, bin, home, selected: nil, reload: false)
  raise IntakeError, '热加载前必须测试新加坡节点' if reload && !selected
  config = cli_config(profile, home, selected: selected)
  path = File.join(home, 'config.yaml')
  previous = File.join(home, 'config.yaml.previous')

  File.open(File.join(home, 'refresh.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
    lock.flock(File::LOCK_EX)
    check_geodata(home)
    Dir.mktmpdir('config-update.', home) do |dir|
      candidate = File.join(dir, 'config.yaml')
      File.open(candidate, 'w', 0o600) do |file|
        file.write(YAML.dump(config))
        file.fsync
      end
      test = IO.popen([mihomo_env, bin, '-t', '-d', home, '-f', candidate], err: [:child, :out], &:read)
      raise IntakeError, '官方 Mihomo 配置校验失败；现有配置未改动' unless $?.success? && test.include?('test is successful')

      if File.file?(path)
        backup = File.join(dir, 'previous.yaml')
        File.link(path, backup)
        File.rename(backup, previous)
      elsif reload
        raise IntakeError, '未找到可回退的现有配置；未进行热加载'
      end
      File.rename(candidate, path)
      next unless reload

      outcome = nil
      begin
        outcome = reload_config(home, path)
      ensure
        unless outcome == :applied
          begin
            File.rename(previous, path)
          rescue SystemCallError
            raise IntakeError, '热加载失败且无法自动还原；旧配置保留在 config.yaml.previous'
          end
        end
      end
      next if outcome == :applied

      # A lost HTTP response can arrive after the running core applied the candidate.
      if outcome == :uncertain && reload_config(home, path) != :applied
        raise IntakeError, '已恢复旧配置文件，但无法确认正在运行的 Mihomo 已回退'
      end
      raise IntakeError, 'Mihomo 热加载未确认成功；已恢复旧配置'
    end
  end
end

def fetch_verified_profile(link, work, bin, policy)
  first = fetch_profile(link, File.join(work, 'bootstrap.yaml'))
  auth = verification_node(first)
  raise IntakeError, '订阅未返回可用的订阅专用节点 02；现有配置未改动' unless auth

  puts '通过订阅专用节点 02 更新同一个订阅。'
  real = with_outbound(bin, auth, policy) do |proxy, _log|
    fetch_profile(link, File.join(work, 'regional.yaml'), proxy)
  end
  real['dns'] = with_node_dns(real['dns'], policy) if policy
  _, nodes = singapore_selection(real)
  verified = nodes.find { |node| probe_singapore(bin, node, policy) }
  raise IntakeError, '新加坡节点未通过实际 HTTPS 测试；现有配置未改动' unless verified

  [real, verified.fetch('name')]
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  File.umask(0o077)
  home = File.dirname(File.realpath(__FILE__))
  bin = File.expand_path('~/.local/bin/mihomo')
  begin
    unless ARGV.empty? || ARGV == ['--reload']
      raise IntakeError, '用法：refresh.rb [--reload]'
    end
    reload = !ARGV.empty?
    link = File.read(File.join(home, 'subscription.url')).strip
    uri = URI.parse(link)
    raise IntakeError, '订阅链接必须为 HTTPS' unless uri.scheme == 'https' && uri.host && !link.match?(/[\r\n]/)
    Dir.mktmpdir('subscription-refresh.', home) do |work|
      real, selected = fetch_verified_profile(link, work, bin, node_dns(home))
      install_profile(real, bin, home, selected: selected, reload: reload)
    end
    puts(reload ? 'CLI 配置已更新并通过本机 Unix 套接字热加载。' : 'CLI 配置已更新。正在运行的 Mihomo 需重新加载。')
  rescue IntakeError, ProxyRoute::Error => e
    warn e.message
    exit 1
  rescue StandardError => e
    warn "刷新中止：#{e.class}；未显示订阅或节点凭据"
    exit 1
  end
end
