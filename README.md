# zig_raytracer

A multithreaded path tracer written in Zig, based on the book series [Ray Tracing in One Weekend](https://raytracing.github.io/books/RayTracingInOneWeekend.html).

## Difrences from the series
- SIMD vector math for some parts
- A basic multithreaded rendering method
- PPM image output is binary
- Next event estimation

## Example renders

All renders are done on a ReleaseFast build. The format was converted from `.ppm` to `.png` using ImageMagick, since github doesn't display `.ppm`. Rendered on a i7-9850H (12 threads).

![Example render #1](images/example_500.png)
![Example render #1 settings](images/example_500_render_info.png)

Rendered with the Cornell box scene at 1080x1080, 500 samples per pixel and 20 ray bounces. Render time is around 6 minutes and 43 seconds.

![Example render #2](images/example_200.png)
![Example render #2 settings](images/example_200_render_info.png) 

Reducing the spp down to 200 gets the render time down to around 2 minutes and 36 seconds, but with visible noise increase.

