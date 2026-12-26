Pod::Spec.new do |s|
  s.name             = 'watch_call'
  s.version          = '0.1.0'
  s.summary          = 'Voice and video calls for the people in a Watch Together room.'
  s.homepage         = 'https://github.com/Sphyix/plezy'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = 'watch_call'
  s.source           = { :path => '.' }
  s.source_files     = 'watch_call/Sources/watch_call/**/*.swift'
  s.dependency 'FlutterMacOS'
  s.dependency 'flutter_webrtc'
  s.platform         = :osx, '14.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version    = '5.0'
end
