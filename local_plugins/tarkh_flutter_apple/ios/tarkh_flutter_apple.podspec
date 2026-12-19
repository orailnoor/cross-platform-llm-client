Pod::Spec.new do |s|
  s.name             = 'tarkh_flutter_apple'
  s.version          = '0.1.0'
  s.summary          = 'Tarkh (quanta_core) engine for PrivateLM on Apple platforms.'
  s.description      = <<-DESC
    Links the Tarkh QuantaCore static engine so Dart FFI can start the
    embedded OpenAI-compatible server in-process on iPad/iPhone.
  DESC
  s.homepage         = 'https://github.com/RubenTorney/tarkh'
  s.license          = { :type => 'AGPL-3.0-or-later' }
  s.author           = { 'Tarkh' => 'https://github.com/RubenTorney/tarkh' }
  s.source           = { :path => '.' }

  s.ios.deployment_target = '16.2'
  s.source_files          = 'Classes/**/*'
  s.vendored_frameworks   = 'Frameworks/QuantaCore.xcframework'
  s.libraries             = 'c++'
  s.static_framework      = true

  # Dart FFI looks the entrypoints up in the process, so the linker must keep
  # them even in release builds.
  keep_syms = %w[
    _quanta_start_server_embedded
    _quanta_stop_server_embedded
    _quanta_server_is_running
    _quanta_server_port
    _quanta_last_error
    _quanta_engine_version
  ].map { |sym| "-Wl,-u,#{sym}" }.join(' ')

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'DEAD_CODE_STRIPPING' => 'NO',
    'STRIP_STYLE' => 'non-global',
  }
  s.user_target_xcconfig = {
    'DEAD_CODE_STRIPPING' => 'NO',
    'STRIP_STYLE' => 'non-global',
    'OTHER_LDFLAGS' => "$(inherited) -lc++ #{keep_syms}",
  }
end
