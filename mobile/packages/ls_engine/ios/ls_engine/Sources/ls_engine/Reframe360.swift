import CoreImage

/// 360° reframe: an equirectangular picture -> a normal view (rectilinear), a fisheye look or a
/// tiny planet (stereographic, looking down), at the output size. Same maths as the Android
/// shader (View360Effect in Effects.kt).
enum Reframe360 {
  private static let kernel: CIWarpKernel? = CIWarpKernel(source: """
    kernel vec2 reframe(vec2 outSize, vec2 inSize, vec4 a, vec4 b) {
      float mode = a.x; float halfFov = a.y; float yaw = a.z; float pitch = a.w; float roll = b.x;
      float aspect = outSize.x / outSize.y;
      vec2 p = destCoord() / outSize * 2.0 - 1.0;
      vec3 d;
      if (mode < 0.5) {
        float k = tan(halfFov);
        d = normalize(vec3(p.x * k, p.y * k / aspect, 1.0));
      } else {
        vec2 q = mode > 1.5 ? p * vec2(max(aspect, 1.0), max(1.0 / aspect, 1.0)) : vec2(p.x, p.y / aspect);
        float r = length(q);
        float th = mode > 1.5 ? 2.0 * atan(r * tan(radians(75.0))) : r * halfFov;
        vec2 dir = r > 0.000001 ? q / r : vec2(0.0);
        d = vec3(sin(th) * dir, cos(th));
      }
      float cr = cos(roll); float sr = sin(roll);
      d = vec3(d.x * cr - d.y * sr, d.x * sr + d.y * cr, d.z);
      float cp = cos(pitch); float sp = sin(pitch);
      d = vec3(d.x, d.y * cp + d.z * sp, -d.y * sp + d.z * cp);
      float cy = cos(yaw); float sy = sin(yaw);
      d = vec3(d.x * cy + d.z * sy, d.y, -d.x * sy + d.z * cy);
      float lon = atan(d.x, d.z);
      float lat = asin(clamp(d.y, -1.0, 1.0));
      vec2 uv = vec2(fract(0.5 + lon / 6.2831853), clamp(0.5 + lat / 3.14159265, 0.0, 1.0));
      return uv * inSize;
    }
    """)

  static func apply(_ img: CIImage, _ v: View360Spec, _ size: CGSize) -> CIImage {
    guard let kernel else { return img }
    let e = img.extent
    let src = img.transformed(by: CGAffineTransform(translationX: -e.origin.x, y: -e.origin.y)).clampedToExtent()
    let mode: CGFloat = v.mode == "wide" ? 1 : v.mode == "planet" ? 2 : 0
    let hfov = min(170, v.mode == "wide" ? v.fov * 1.5 : v.fov)
    let rad = { (deg: Double) in CGFloat(deg * .pi / 180) }
    let pitch = v.mode == "planet" ? v.pitch - 90 : v.pitch
    let out = kernel.apply(
      extent: CGRect(origin: .zero, size: size),
      roiCallback: { _, _ in CGRect(origin: .zero, size: e.size) },
      image: src,
      arguments: [
        CIVector(x: size.width, y: size.height), CIVector(x: e.width, y: e.height),
        CIVector(x: mode, y: rad(hfov / 2), z: rad(v.yaw), w: rad(pitch)), CIVector(x: rad(v.roll), y: 0, z: 0, w: 0),
      ])
    return out ?? img
  }
}
