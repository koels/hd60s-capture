/* SPDX-License-Identifier: GPL-2.0-only
 * Renders the app icon into an .iconset directory. The mark is the S of HD60 S
 * drawn as one signal trace, with the input lit at its open end. Coordinates are
 * the 1024 grid of the Figma master.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void draw(CGContextRef cg,double s) {
 CGContextScaleCTM(cg,s/1024,s/1024);
 CGContextTranslateCTM(cg,0,1024);CGContextScaleCTM(cg,1,-1);
 int tiny=s<=32;

 CGPathRef tile=CGPathCreateWithRoundedRect(CGRectMake(92,92,840,840),188,188,NULL);
 CGContextSetRGBFillColor(cg,.082,.090,.102,1);
 CGContextAddPath(cg,tile);CGContextFillPath(cg);
 if(!tiny) {
  CGContextSetRGBStrokeColor(cg,.227,.243,.271,1);CGContextSetLineWidth(cg,3);
  CGContextAddPath(cg,tile);CGContextStrokePath(cg);
 }
 CGPathRelease(tile);

 /* Small sizes get a heavier trace: at the design weight the counters stay open
  * but the strokes go grey. */
 CGContextSetRGBStrokeColor(cg,.957,.961,.965,1);
 CGContextSetLineWidth(cg,tiny?108:88);
 CGContextSetLineCap(cg,kCGLineCapRound);CGContextSetLineJoin(cg,kCGLineJoinRound);
 CGContextMoveToPoint(cg,566,350);CGContextAddLineToPoint(cg,431,350);
 CGContextAddArc(cg,431,431,81,-M_PI_2,M_PI_2,1);
 CGContextAddLineToPoint(cg,593,512);
 CGContextAddArc(cg,593,593,81,-M_PI_2,M_PI_2,0);
 CGContextAddLineToPoint(cg,350,674);
 CGContextStrokePath(cg);

 double r=tiny?54:44;
 CGContextSetRGBFillColor(cg,.949,.663,.231,1);
 CGContextFillEllipseInRect(cg,CGRectMake(690-r,350-r,2*r,2*r));
}
static int emit(const char *dir,const char *name,int pixels) {
 CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
 CGContextRef cg=CGBitmapContextCreate(NULL,pixels,pixels,8,0,rgb,kCGImageAlphaPremultipliedFirst|kCGBitmapByteOrder32Little);
 CGColorSpaceRelease(rgb);
 if(!cg) return -1;
 draw(cg,pixels);
 CGImageRef image=CGBitmapContextCreateImage(cg);
 char path[1024];snprintf(path,sizeof path,"%s/%s",dir,name);
 CFStringRef sp=CFStringCreateWithCString(NULL,path,kCFStringEncodingUTF8);
 CFURLRef url=CFURLCreateWithFileSystemPath(NULL,sp,kCFURLPOSIXPathStyle,false);
 CGImageDestinationRef out=CGImageDestinationCreateWithURL(url,CFSTR("public.png"),1,NULL);
 int rc=-1;
 if(out) { CGImageDestinationAddImage(out,image,NULL);rc=CGImageDestinationFinalize(out)?0:-1;CFRelease(out); }
 CFRelease(url);CFRelease(sp);CGImageRelease(image);CGContextRelease(cg);
 if(rc) fprintf(stderr,"could not write %s\n",path);
 return rc;
}
int main(int argc,char **argv) {
 if(argc!=2) { fprintf(stderr,"usage: %s <output.iconset>\n",argv[0]);return 2; }
 struct { const char *name;int pixels; } wanted[]={
  {"icon_16x16.png",16},{"icon_16x16@2x.png",32},
  {"icon_32x32.png",32},{"icon_32x32@2x.png",64},
  {"icon_128x128.png",128},{"icon_128x128@2x.png",256},
  {"icon_256x256.png",256},{"icon_256x256@2x.png",512},
  {"icon_512x512.png",512},{"icon_512x512@2x.png",1024},
 };
 for(unsigned i=0;i<sizeof wanted/sizeof *wanted;i++)
  if(emit(argv[1],wanted[i].name,wanted[i].pixels)) return 1;
 return 0;
}
