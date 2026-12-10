#!/usr/bin/ruby
require 'json'
require 'open3'
require 'uri'
require 'yaml'

class SingaporeSelection
  SG = /新加坡|新嘉坡|Singapore|🇸🇬|\bSG\b/i
  AUTH = /订阅专用节点|訂閱專用節點/
  BUILT_INS = %w[Direct Reject RejectDrop Compatible Pass Dns].freeze
  WORKERS = 4
  PROBE_QUERY = URI.encode_www_form(url: 'https://cp.cloudflare.com/generate_204', timeout: 4_000, expected: 204)

  def initialize(home)
    @home = home
    @socket = File.join(home, 'mihomo.sock')
  end

  def run
    # The live API returns a map; the local config gives selectors their priority.
    groups = YAML.safe_load(File.read(File.join(@home, 'config.yaml')), aliases: true).fetch('proxy-groups')
    proxies = JSON.parse(request('/proxies', 200)).fetch('proxies')
    groups.each do |group|
      next unless group['type'] == 'select'

      group_name = group.fetch('name')
      selector = proxies[group_name]
      next unless selector && selector['type'] == 'Selector'

      candidates = selector.fetch('all').select do |name|
        name.match?(SG) && !name.match?(AUTH) && real_node?(proxies[name])
      end
      return select_fastest(group_name, selector['now'], candidates) unless candidates.empty?
    end

    warn 'SG: 0 candidates; selection unchanged'
    false
  end

  private

  def real_node?(proxy)
    proxy && !proxy.key?('all') && !BUILT_INS.include?(proxy.fetch('type'))
  end

  def select_fastest(group_name, current, candidates)
    pending = Queue.new
    candidates.each_with_index { |name, index| pending << [name, index] }
    pending.close
    results = Array.new([WORKERS, candidates.size].min) do
      Thread.new do
        successes = []
        while (work = pending.pop)
          name, index = work
          delay = measure(name)
          successes << [delay, name == current ? 0 : 1, index, name] if delay
        end
        successes
      end
    end.flat_map(&:value)

    fastest = results.min
    unless fastest
      warn "SG: 0/#{candidates.size} tests succeeded; selection unchanged"
      return false
    end

    delay, _, index, name = fastest
    if name != current && request(proxy_path(group_name), 204, put: { name: name }).nil?
      warn "SG: #{results.size}/#{candidates.size} tested, fastest #{delay} ms; update failed"
      return false
    end

    # The ordinal identifies the node within the primary selector's SG candidates
    # without copying any subscription-controlled display label into the logs.
    puts "SG: #{results.size}/#{candidates.size} tested; selected SG ##{index + 1} (#{delay} ms)"
    true
  end

  def measure(name)
    body = request("#{proxy_path(name)}/delay?#{PROBE_QUERY}", 200)
    return unless body

    delay = JSON.parse(body)['delay']
    delay if delay.is_a?(Integer) && delay.positive?
  rescue JSON::ParserError
    nil
  end

  def proxy_path(name)
    '/proxies/' + URI.encode_www_form_component(name).gsub('+', '%20')
  end

  def request(path, expected_status, put: nil)
    args = %W[-q --silent --noproxy * --unix-socket #{@socket} --max-time 5 --path-as-is --write-out \n%{http_code}]
    args.concat(%w[--request PUT --header Content-Type:application/json --data-binary @-]) if put
    output, _, status = Open3.capture3('/usr/bin/curl', *args, "http://localhost#{path}", stdin_data: put ? JSON.generate(put) : '')
    return unless status.success?

    body, _, code = output.rpartition("\n")
    body if code == expected_status.to_s
  end
end

if $PROGRAM_NAME == __FILE__
  # Suppress Ruby's thread exception dump, which could contain a private name or path.
  Thread.report_on_exception = false
  begin
    exit(SingaporeSelection.new(File.dirname(File.realpath(__FILE__))).run ? 0 : 1)
  rescue StandardError
    warn 'SG: selection aborted'
    exit 1
  end
end
