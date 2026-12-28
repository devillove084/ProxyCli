# Offline tests. No real subscription, proxy server or user config required.
require 'minitest/autorun'
require_relative 'refresh'
require_relative 'select-sg'

class ProxyTest < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir
    @home = File.join(@tmp, 'mihomo')
    Dir.mkdir(@home)
    @node = { 'name' => 'SG 1', 'server' => 'edge.example.test', 'port' => 443 }
    @profile = {
      'proxies' => [@node],
      'proxy-groups' => [
        { 'name' => 'Primary', 'type' => 'select', 'proxies' => ['SG 1'] },
        { 'name' => 'Video', 'type' => 'select', 'proxies' => ['Primary', 'SG 1'] },
        { 'name' => 'Local', 'type' => 'select', 'proxies' => ['DIRECT'] }
      ]
    }
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def configure(port = 1080, groups = %w[Primary Video])
    File.write(File.join(@home, 'fallback.yaml'), YAML.dump('port' => port, 'groups' => groups))
    ProxyRoute.load(@home)
  end

  def test_opt_in
    assert_nil ProxyRoute.load(@home)
    assert_equal [@node], cli_config(@profile, @home)['proxies']
    configure
    config = cli_config(@profile, @home)
    assert_equal '127.0.0.1', config['proxies'].last['server']
    assert_equal 1080, config['proxies'].last['port']
    assert_equal ['DIRECT'], config['proxy-groups'].last['proxies']
    assert_equal ['SG 1', ProxyRoute::NAME], config['proxy-groups'].first['proxies']
    assert_equal ['SG 1'], @profile['proxy-groups'].first['proxies']
  end

  def test_invalid_settings
    [0, 65_536, '1080', 17_890].each { |port| assert_raises(ProxyRoute::Error) { configure(port) } }
    [[], %w[GLOBAL], %w[Video Video]].each do |groups|
      assert_raises(ProxyRoute::Error) { configure(1080, groups) }
    end
    configure(1080, %w[Missing])
    assert_raises(ProxyRoute::Error) { cli_config(@profile, @home) }
  end

  def test_name_collision
    configure
    @profile['proxies'] << @node.merge('name' => ProxyRoute::NAME)
    assert_raises(ProxyRoute::Error) { cli_config(@profile, @home) }
  end

  def test_policy_applies_to_both_download_and_probe
    policy = { 'edge.example.test' => ['https://resolver.example.test/dns-query'] }
    File.write(File.join(@home, 'node-dns.yaml'), YAML.dump(policy))
    calls = []
    define_singleton_method(:fetch_profile) do |_, _, proxy = nil|
      proxy ? @profile : { 'proxies' => [@node.merge('name' => '订阅专用节点02')] }
    end
    define_singleton_method(:with_outbound) do |_, node, dns, &block|
      calls << [node['name'], dns]
      block.call('local', nil)
    end
    define_singleton_method(:probe_singapore) { |_, node, dns| calls << [node['name'], dns] }
    capture_io do
      real, selected = fetch_verified_profile('https://example.test', @home, 'unused', node_dns(@home))
      assert_equal 'SG 1', selected
      assert_equal policy, cli_config(real, @home).dig('dns', 'proxy-server-nameserver-policy')
    end
    assert_equal [['订阅专用节点02', policy], ['SG 1', policy]], calls
  end

  def test_invalid_policy
    File.write(File.join(@home, 'node-dns.yaml'), "edge.example.test: http://resolver.example.test\n")
    assert_raises(IntakeError) { node_dns(@home) }
  end

  def fake_route
    route = configure
    config = cli_config(@profile, @home)
    File.write(File.join(@home, 'config.yaml'), YAML.dump(config))
    live = { ProxyRoute::NAME => { 'type' => 'Socks5' } }
    config['proxy-groups'].each do |g|
      live[g['name']] = { 'type' => 'Selector', 'all' => g['proxies'], 'now' => g['proxies'].first }
    end
    route.define_singleton_method(:check_listener) {}
    route.define_singleton_method(:request) do |path, name = nil|
      if name
        group = URI.decode_www_form_component(path.split('/').last)
        raise ProxyRoute::Error unless live.fetch(group)['all'].include?(name)
        live[group]['now'] = name
      else
        JSON.generate('proxies' => live)
      end
    end
    [route, live]
  end

  def test_repeat_and_restore
    route, live = fake_route
    capture_io do
      2.times { route.run('fallback') }
      assert_equal ProxyRoute::NAME, live['Primary']['now']
      assert_equal 'DIRECT', live['Local']['now']
      route.run('restore')
      assert_equal 'SG 1', live['Primary']['now']
      assert_equal 'Primary', live['Video']['now']
      refute File.exist?(File.join(@home, 'fallback-state.json'))
    end
  end

  def test_restore_respects_manual_change_and_missing_node
    route, live = fake_route
    capture_io do
      route.run('fallback')
      live['Video']['now'] = 'SG 1'
      live['Primary']['all'] = ['SG 2', ProxyRoute::NAME]
      route.run('restore')
    end
    assert_equal 'SG 1', live['Video']['now']
    assert_equal 'SG 2', live['Primary']['now']
  end

  def test_partial_failure_rolls_back
    route, live = fake_route
    route.define_singleton_method(:select) do |group, name|
      raise ProxyRoute::Error if group == 'Video' && name == ProxyRoute::NAME
      live[group]['now'] = name
    end
    assert_raises(ProxyRoute::Error) { route.run('fallback') }
    assert_equal 'SG 1', live['Primary']['now']
    assert_equal 'Primary', live['Video']['now']
  end

  def test_fallback_requires_socks5_greeting
    route = configure
    socket = StringIO.new
    socket.define_singleton_method(:read) { |_| "HT" }
    connect = proc { |*_, &block| block.call(socket) }
    Socket.stub(:tcp, connect) do
      assert_raises(ProxyRoute::Error) { route.send(:check_listener) }
      assert_equal "\x05\x01\x00", socket.string
    end
  end

  def rank(samples)
    selector = SingaporeSelection.new(@home)
    selector.define_singleton_method(:measure) { |name| samples.fetch(name).shift }
    chosen = nil
    selector.define_singleton_method(:request) { |_, _, put:| chosen = put[:name] }
    capture_io { selector.send(:select_fastest, 'Primary', 'other', samples.keys) }
    chosen
  end

  def test_reliability_first
    assert_equal 'stable', rank('flaky' => [2, 2, nil, 2, 2], 'stable' => [50] * 5)
    assert_nil rank('bad' => [nil, nil, 1, 1, nil])
  end

  def test_median_then_peak
    assert_equal 'steady', rank('spiky' => [1, 2, 4, 5, 100], 'steady' => [4] * 5)
    assert_equal 'quicker', rank('slow' => [5, 5, 6, 6, nil], 'quicker' => [2, 3, 7, 100, nil])
  end
end
