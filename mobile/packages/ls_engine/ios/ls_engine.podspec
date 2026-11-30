#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint ls_engine.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'ls_engine'
  s.version          = '0.0.1'
  s.summary          = 'Lossless Studio native video engine (iOS)'
  s.description      = <<-DESC
Lossless Studio native video engine (iOS)
                       DESC
  s.homepage         = 'https://github.com/purmarili/lossless-studio'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Lossless Studio' => 'https://github.com/purmarili/lossless-studio' }
  s.source           = { :path => '.' }
  s.source_files = 'ls_engine/Sources/ls_engine/**/*.swift', 'ls_engine/Sources/rnnoise/**/*.{c,h}'
  s.public_header_files = 'ls_engine/Sources/rnnoise/include/rnnoise.h'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'

  # If your plugin requires a privacy manifest, for example if it uses any
  # required reason APIs, update the PrivacyInfo.xcprivacy file to describe your
  # plugin's privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  s.resource_bundles = {'ls_engine_privacy' => ['ls_engine/Sources/ls_engine/PrivacyInfo.xcprivacy']}
end
