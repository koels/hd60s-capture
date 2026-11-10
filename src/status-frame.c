/* SPDX-License-Identifier: GPL-2.0-only */
#include "status-frame.h"
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* Drawn on a 960 x 720 canvas, scaled to fit and centred, so the app window and
 * an OBS source of any shape get the same composition. The canvas keeps its
 * bottom 100 clear for the app's control module. */
#define CANVAS_W 960.
#define CANVAS_H 720.
#define Y(v) (CANVAS_H-(v))
#define LEFT 84.
#define COLUMN 792.

typedef struct { double r,g,b; } ink;
static const ink SURFACE={.055,.059,.067};
static const ink PLATE={.098,.106,.118};
static const ink LINE={.200,.216,.239};
static const ink PRIMARY={.957,.961,.965};
static const ink SECONDARY={.682,.702,.729};
static const ink ATTENTION={.949,.663,.231};
static const ink FAULT={.898,.282,.302};
static const ink FAULT_TEXT={1,.600,.600};

typedef enum { LINK_OK,LINK_BROKEN,LINK_IDLE } link_state;
typedef struct { const char *title,*body; } step;
typedef struct { CTFontRef label,note,heading,body,check_title,check_body; } fonts;

/* Wrapped text inside `w`, with the top of the first line at canvas y `top`.
 * Returns the height it took; a NULL context only measures. */
static double text(CGContextRef cg,const char *string,CTFontRef font,ink c,double x,double top,double w,CTTextAlignment align) {
 CFStringRef s=CFStringCreateWithCString(NULL,string,kCFStringEncodingUTF8);
 if(!s || !font) { if(s)CFRelease(s);return 0; }
 CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
 CGFloat parts[]={c.r,c.g,c.b,1};CGColorRef color=CGColorCreate(rgb,parts);
 CTParagraphStyleSetting setting={kCTParagraphStyleSpecifierAlignment,sizeof align,&align};
 CTParagraphStyleRef style=CTParagraphStyleCreate(&setting,1);
 const void *keys[]={kCTFontAttributeName,kCTForegroundColorAttributeName,kCTParagraphStyleAttributeName};
 const void *values[]={font,color,style};
 CFDictionaryRef attrs=CFDictionaryCreate(NULL,keys,values,3,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
 CFAttributedStringRef attributed=CFAttributedStringCreate(NULL,s,attrs);
 CTFramesetterRef setter=CTFramesetterCreateWithAttributedString(attributed);
 CGSize size=CTFramesetterSuggestFrameSizeWithConstraints(setter,CFRangeMake(0,0),NULL,CGSizeMake(w,CGFLOAT_MAX),NULL);
 double height=ceil(size.height);
 if(cg) {
  CGPathRef path=CGPathCreateWithRect(CGRectMake(x,Y(top)-height,w,height),NULL);
  CTFrameRef frame=CTFramesetterCreateFrame(setter,CFRangeMake(0,0),path,NULL);
  CTFrameDraw(frame,cg);
  CFRelease(frame);CGPathRelease(path);
 }
 CFRelease(setter);CFRelease(attributed);CFRelease(attrs);CFRelease(style);CGColorRelease(color);CGColorSpaceRelease(rgb);CFRelease(s);
 return height;
}
static void rounded_rect(CGContextRef cg,CGRect r,double radius) {
 CGPathRef path=CGPathCreateWithRoundedRect(r,radius,radius,NULL);
 CGContextAddPath(cg,path);CGPathRelease(path);
}
/* One part of the chain. `present` is false for what cannot be vouched for: a
 * dashed outline with no fill, not a dimmer working part. */
static void part(CGContextRef cg,const fonts *f,double x,double top,double w,double h,const char *title,const char *note,int present) {
 CGRect r=CGRectMake(x,Y(top)-h,w,h);
 if(present) {
  CGContextSetRGBFillColor(cg,PLATE.r,PLATE.g,PLATE.b,1);
  rounded_rect(cg,r,6);CGContextFillPath(cg);
 }
 CGContextSaveGState(cg);
 if(!present) { CGFloat dash[]={4,4};CGContextSetLineDash(cg,0,dash,2); }
 CGContextSetRGBStrokeColor(cg,LINE.r,LINE.g,LINE.b,1);CGContextSetLineWidth(cg,1);
 rounded_rect(cg,CGRectInset(r,.5,.5),6);CGContextStrokePath(cg);
 CGContextRestoreGState(cg);
 text(cg,title,f->label,PRIMARY,x+14,top+11,w-28,kCTTextAlignmentLeft);
 text(cg,note,f->note,SECONDARY,x+14,top+31,w-28,kCTTextAlignmentLeft);
}
/* The fault is the only thick, coloured run in the chain, so it is what the eye lands on. */
static void wire(CGContextRef cg,const fonts *f,double x,double w,double top,double h,const char *name,const char *note,link_state state,ink accent,ink accent_text) {
 double y=Y(top+h/2);
 ink c=state==LINK_BROKEN?accent:state==LINK_OK?SECONDARY:LINE,label=state==LINK_BROKEN?accent_text:SECONDARY;
 CGContextSetRGBFillColor(cg,c.r,c.g,c.b,1);
 double t=state==LINK_BROKEN?4:2;
 CGContextFillRect(cg,CGRectMake(x,y-t/2,w,t));
 text(cg,name,f->label,label,x,top+h/2-22,w,kCTTextAlignmentCenter);
 text(cg,note,f->note,label,x,top+h/2+7,w,kCTTextAlignmentCenter);
}
/* Things to check, not a sequence, so they carry no numbers and no cards: a rule
 * and a line of type each. `lead` is the likeliest fix; its rule takes the accent. */
static double checks(CGContextRef cg,const fonts *f,const step *list,int lead,double top) {
 double w=248,gap=24,x=LEFT,tallest=0;
 for(int i=0;i<3;i++,x+=w+gap) {
  if(cg) {
   ink rule=i==lead?ATTENTION:LINE;double t=i==lead?2:1;
   CGContextSetRGBFillColor(cg,rule.r,rule.g,rule.b,1);
   CGContextFillRect(cg,CGRectMake(x,Y(top)-t,w,t));
  }
  double a=text(cg,list[i].title,f->check_title,PRIMARY,x,top+10,w,kCTTextAlignmentLeft);
  double b=text(cg,list[i].body,f->check_body,SECONDARY,x,top+10+a+4,w,kCTTextAlignmentLeft);
  if(10+a+4+b>tallest) tallest=10+a+4+b;
 }
 return tallest;
}

static uint8_t *render(unsigned width,unsigned height,hd_status status,int slow,const char *title_override,const char *detail_override) {
 if(width<160 || height<120 || width>4096 || height>2160) return NULL;
 uint8_t *pixels=calloc((size_t)width*height,4);if(!pixels)return NULL;
 CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
 CGContextRef cg=CGBitmapContextCreate(pixels,width,height,8,width*4,rgb,kCGImageAlphaPremultipliedFirst|kCGBitmapByteOrder32Little);
 CGColorSpaceRelease(rgb);
 if(!cg) { free(pixels);return NULL; }
 CGContextSetRGBFillColor(cg,SURFACE.r,SURFACE.g,SURFACE.b,1);
 CGContextFillRect(cg,CGRectMake(0,0,width,height));

 static const step no_signal[3]={
  {"Turn the console on","Wake it fully if it is in rest or standby mode."},
  {"Check HDMI IN","The cable from the console goes in the port marked IN, not OUT."},
  {"Protected video","HDCP sources show no picture. Turn HDCP off in the console's settings if it has the option."}};
 static const step no_card[3]={
  {"Plug in the card","USB-C into the HD60 S, the other end into this Mac."},
  {"Use a USB 3 cable","USB-C to USB-A cables must be rated for USB 3.0 (5 Gb/s). Many only carry USB 2.0."},
  {"Skip the hub","If it is on a hub or display, try a port on the Mac itself."}};
 static const step slow_link[3]={
  {"Plug into the Mac","Use a port on the Mac itself. Hubs, keyboards and displays often run at USB 2.0."},
  {"Use a USB 3 cable","USB-C to USB-A cables must be rated for USB 3.0 (5 Gb/s). Many only carry USB 2.0 speeds."},
  {"Reconnect","Unplug the card for a few seconds. Speed is checked again when it is plugged back in."}};

 const char *title="Starting up",*detail="Opening the capture card";
 const char *source_note="",*card_note="",*hdmi_note="",*usb_note="";
 const step *list=NULL;int lead=-1,card_present=1,source_known=1;
 link_state hdmi=LINK_IDLE,usb=LINK_IDLE;ink accent=SECONDARY,accent_text=SECONDARY;
 switch(status) {
 case HD_DISCONNECTED:
  title="Connect your HD60 S";detail="No capture card was found on USB. Plug it into this Mac and the preview starts on its own.";
  source_note="Unknown";card_note="Not found";usb_note="Not connected";
  usb=LINK_BROKEN;card_present=source_known=0;list=no_card;accent=accent_text=ATTENTION;break;
 case HD_NO_SIGNAL:
  title="Waiting for a picture";detail="The HD60 S is connected and ready, but nothing is coming in on its HDMI IN port. Preview starts on its own when a signal arrives.";
  source_note="Not detected";card_note="Connected";hdmi_note="No signal";usb_note="Connected";
  hdmi=LINK_BROKEN;usb=LINK_OK;source_known=0;list=no_signal;accent=accent_text=ATTENTION;break;
 case HD_BUSY:
  title="Card already in use";detail="Another app has the HD60 S open. Close it to capture here.";
  source_note="Unknown";card_note="In use";usb_note="Held by another app";
  usb=LINK_BROKEN;source_known=0;accent=accent_text=ATTENTION;break;
 case HD_ERROR:
  title="Capture stopped";detail="Reconnecting. Reseat the USB cable if this keeps happening.";
  source_note="Unknown";card_note="Stopped";hdmi_note="Interrupted";usb_note="Interrupted";
  hdmi=usb=LINK_BROKEN;accent=FAULT;accent_text=FAULT_TEXT;source_known=0;break;
 case HD_INITIALIZING:case HD_LIVE:break;
 }
 if(slow) {
  title="Plugged in at USB 2.0 speed";detail="The HD60 S is connected, but the cable or port only runs at USB 2.0. The card needs USB 3 to send video, so there is no picture.";
  source_note="Can't reach";card_note="Connected";hdmi_note="";usb_note="480 Mb/s";
  hdmi=LINK_IDLE;usb=LINK_BROKEN;accent=accent_text=ATTENTION;source_known=0;list=slow_link;lead=1;
 }
 if(title_override && *title_override)title=title_override;
 if(detail_override && *detail_override)detail=detail_override;

 double scale=fmin(width/CANVAS_W,height/CANVAS_H);
 CGContextTranslateCTM(cg,(width-CANVAS_W*scale)/2,(height-CANVAS_H*scale)/2);
 CGContextScaleCTM(cg,scale,scale);

 fonts f={CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem,13,NULL),CTFontCreateUIFontForLanguage(kCTFontUIFontSystem,12,NULL),
  CTFontCreateWithName(CFSTR(".AppleSystemUIFontBold"),40,NULL),CTFontCreateUIFontForLanguage(kCTFontUIFontSystem,16,NULL),
  CTFontCreateUIFontForLanguage(kCTFontUIFontEmphasizedSystem,14,NULL),CTFontCreateUIFontForLanguage(kCTFontUIFontSystem,13,NULL)};

 /* The column is centred between the top edge and the control module, so it is
  * measured before it is drawn. */
 double part_h=58,text_w=640;
 double heading_h=text(NULL,title,f.heading,PRIMARY,0,0,COLUMN,kCTTextAlignmentLeft);
 double detail_h=text(NULL,detail,f.body,SECONDARY,0,0,text_w,kCTTextAlignmentLeft);
 double total=part_h+30+heading_h+10+detail_h;
 if(list) total+=30+checks(NULL,&f,list,lead,0);
 double top=(CANVAS_H-100-total)/2;if(top<28)top=28;

 double part_w=150,wire_w=(COLUMN-3*part_w)/2;
 wire(cg,&f,LEFT+part_w,wire_w,top,part_h,"HDMI",hdmi_note,hdmi,accent,accent_text);
 wire(cg,&f,LEFT+2*part_w+wire_w,wire_w,top,part_h,slow?"USB 2.0":"USB",usb_note,usb,accent,accent_text);
 part(cg,&f,LEFT,top,part_w,part_h,"Source",source_note,source_known);
 part(cg,&f,LEFT+part_w+wire_w,top,part_w,part_h,"HD60 S",card_note,card_present);
 part(cg,&f,LEFT+2*(part_w+wire_w),top,part_w,part_h,"This Mac","Ready",1);

 double y=top+part_h+30;
 text(cg,title,f.heading,PRIMARY,LEFT,y,COLUMN,kCTTextAlignmentLeft);y+=heading_h+10;
 text(cg,detail,f.body,SECONDARY,LEFT,y,text_w,kCTTextAlignmentLeft);y+=detail_h;
 if(list) checks(cg,&f,list,lead,y+30);

 CTFontRef all[]={f.label,f.note,f.heading,f.body,f.check_title,f.check_body};
 for(unsigned i=0;i<sizeof all/sizeof *all;i++) if(all[i])CFRelease(all[i]);
 CGContextRelease(cg);
 return pixels;
}
uint8_t *hd_status_frame(unsigned width,unsigned height,hd_status status) {
 return render(width,height,status,0,NULL,NULL);
}
uint8_t *hd_status_frame_text(unsigned width,unsigned height,hd_status status,
                              const char *title_override,const char *detail_override) {
 return render(width,height,status,0,title_override,detail_override);
}
uint8_t *hd_slow_link_frame(unsigned width,unsigned height) {
 return render(width,height,HD_ERROR,1,NULL,NULL);
}
