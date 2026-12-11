Pod::Spec.new do |s|
  s.name             = 'mehery_sender'
  s.version          = '0.1.20'
  s.summary          = 'Mehery PushApp Flutter SDK — iOS notification action buttons.'
  s.description      = <<-DESC
Registers notification categories so dashboard CTA buttons appear on iOS pushes.
                       DESC
  s.homepage         = 'https://github.com/mehery-soccom/PushApp-Flutter'
  s.license          = { :file => '../LICENSE' }
  s.author           = 'Mehery'
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '12.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version    = '5.0'
end
