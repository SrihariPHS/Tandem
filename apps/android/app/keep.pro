# Called by name from the native host.
-keep class com.srihari.tandem.app.Phone { public *; }
-keepclasseswithmembernames class * { native <methods>; }
-keep class livekit.org.webrtc.** { *; }
-dontwarn livekit.org.webrtc.**
