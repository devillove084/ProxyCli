#!/usr/bin/ruby
require 'json'
require 'open3'
require 'socket'
require 'tempfile'
require 'timeout'
require 'uri'
require 'yaml'

# A local SOCKS5 proxy is opt-in. Only explicitly listed selectors may change.
class ProxyRoute
  NAME = 'ProxyCli Fallback'.freeze
  class Error < StandardError; end

  def self.load(home)
    path = File.join(home, 'fallback.yaml')
    return unless File.file?(path)

    settings = YAML.safe_load(File.read(path), aliases: false)
    unless settings.is_a?(Hash) && (settings.keys - %w[port groups]).empty?
      raise Error, 'fallback.yaml 仅支持 port 和 groups'
    end
    new(home, settings['port'], settings['groups'])
  rescue Psych::Exception
    raise Error, 'fallback.yaml 格式无效'
  end

  def initialize(home, port, groups)
    unless port.is_a?(Integer) && (1..65_535).cover?(port) && port != 17_890
      raise Error, '备用端口无效或指向 Mihomo 自身'
    end
    unless groups.is_a?(Array) && !groups.empty? && groups.uniq == groups &&
           groups.all? { |g| g.is_a?(String) && !g.strip.empty? && g != 'GLOBAL' }
      raise Error, 'groups 需要列出不重复的 select 分组名称'
    end
    @home = home
    @groups = groups
    @node = { 'name' => NAME, 'type' => 'socks5', 'server' => '127.0.0.1',
              'port' => port, 'udp' => false }
    @state = File.join(home, 'fallback-state.json')
  end

  def attach(config)
    groups = config.fetch('proxy-groups')
    nodes = config.fetch('proxies')
    if (groups + nodes).any? { |n| n['name'] == NAME }
      raise Error, '订阅与备用代理名称冲突'
    end
    selectors = groups.select { |g| g['type'] == 'select' && @groups.include?(g['name']) }
    unless selectors.map { |g| g['name'] }.sort == @groups.sort &&
           selectors.all? { |g| g['proxies'].is_a?(Array) && !g['proxies'].empty? }
      raise Error, '请检查 fallback.yaml 中指定的 select 分组'
    end
    config['proxies'] = nodes + [@node]
    config['proxy-groups'] = groups.map do |group|
      next group unless selectors.include?(group)

      group.merge('proxies' => group['proxies'] + [NAME])
    end
  end

  def run(mode)
    raise Error, '用法：route.rb status|fallback|restore' unless %w[status fallback restore].include?(mode)

    File.open(File.join(@home, 'refresh.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      live = selectors
      before = live.transform_values { |s| s.fetch('now') }
      if mode == 'status'
        before.each { |group, name| puts "#{group} -> #{name}" }
        return
      end

      saved = File.file?(@state) ? JSON.parse(File.read(@state)) : {}
      if mode == 'fallback'
        check_listener
        save(saved.merge(before.reject { |_, name| name == NAME }))
        desired = before.transform_values { NAME }
      else
        desired = before.dup
        before.each do |group, name|
          next unless name == NAME

          choices = live[group]['all'] - [NAME]
          desired[group] = choices.include?(saved[group]) ? saved[group] : choices.first
          raise Error, '没有可恢复的分组选项' unless desired[group]
        end
      end
      switch(before, desired)
      File.delete(@state) if mode == 'restore' && File.file?(@state)
      puts "route: #{mode} (#{desired.size} groups)"
    end
  end

  private

  def check_listener
    # A TCP connection alone can also succeed on an unrelated service.
    Timeout.timeout(3) do
      Socket.tcp('127.0.0.1', @node['port'], connect_timeout: 2) do |socket|
        socket.write("\x05\x01\x00")
        raise Error, '备用端口未接受 SOCKS5 免认证握手' unless socket.read(2) == "\x05\x00"
      end
    end
  rescue SystemCallError, SocketError, Timeout::Error, IOError
    raise Error, '备用 SOCKS5 服务不可用'
  end

  def save(groups)
    Tempfile.create('.fallback-', @home) do |file|
      file.write(JSON.generate(groups))
      file.close
      File.rename(file.path, @state)
    end
  end

  def selectors
    config = YAML.safe_load(File.read(File.join(@home, 'config.yaml')), aliases: true)
    proxies = JSON.parse(request('/proxies')).fetch('proxies')
    unless config.fetch('proxies').include?(@node) && proxies.dig(NAME, 'type') == 'Socks5'
      raise Error, '请先刷新并加载包含备用代理的配置'
    end
    @groups.each_with_object({}) do |group, result|
      selector = proxies[group]
      unless selector && selector['type'] == 'Selector' && selector.fetch('all').include?(NAME)
        raise Error, '备用代理未加入指定分组，请检查配置并刷新'
      end
      result[group] = selector
    end
  end

  def switch(before, desired)
    changed = []
    desired.each do |group, name|
      next if name == before[group]

      changed << group
      select(group, name)
    end
    raise Error unless selectors.transform_values { |s| s['now'] } == desired
  rescue StandardError
    failed = changed.reverse.reject do |group|
      begin
        select(group, before[group])
        true
      rescue StandardError
        false
      end
    end
    raise Error, '切换失败，部分分组未能回滚，请检查 status' unless failed.empty?
    raise Error, '切换失败，已回滚本次更改'
  end

  def select(group, name)
    path = '/proxies/' + URI.encode_www_form_component(group).gsub('+', '%20')
    request(path, name)
  end

  def request(path, name = nil)
    args = ['/usr/bin/curl', '-q', '--silent', '--noproxy', '*', '--unix-socket',
            File.join(@home, 'mihomo.sock'), '--max-time', '5', '--path-as-is',
            '--write-out', "\n%{http_code}"]
    args.concat(%w[--request PUT --header Content-Type:application/json --data-binary @-]) if name
    data = name ? JSON.generate('name' => name) : ''
    output, _, status = Open3.capture3(*args, "http://localhost#{path}", stdin_data: data)
    body, _, code = output.rpartition("\n")
    raise Error, 'Mihomo 控制接口请求失败' unless status.success? && code == (name ? '204' : '200')

    body
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  begin
    route = ProxyRoute.load(File.dirname(File.realpath(__FILE__)))
    abort '请先配置 fallback.yaml 并刷新订阅' unless route
    route.run(ARGV.first || 'status')
  rescue ProxyRoute::Error => e
    abort e.message
  rescue StandardError
    abort '无法读取分组或更新状态，请检查本机配置与控制接口'
  end
end
