#!/usr/bin/env node
// SPDX-License-Identifier: GPL-3.0-only
// Optional source for the two bundled test films. No external media is used.
// Run with Node 20+, @napi-rs/canvas, and FFmpeg (libx264) on PATH.
//   npm install --prefix /tmp/hg-render @napi-rs/canvas@0.1.100
//   NODE_PATH=/tmp/hg-render/node_modules node scripts/generate-demos.cjs
const {createCanvas} = require('@napi-rs/canvas');
const {once} = require('node:events');
const {spawn} = require('node:child_process');
const {join} = require('node:path');
const {PI, cos, sin} = Math;
const fps = 24, seconds = 20, frames = fps*seconds, turn = 2*PI;
const cream = '#ffefde', flame = '#ff7044';
function scene(tall) {
    const w = tall ? 540 : 960, h = tall ? 960 : 540;
    const cx = w/2, lineY = tall ? 603 : 353;
    const canvas = createCanvas(w*4/3,h*4/3), g = canvas.getContext('2d');
    g.scale(4/3,4/3);
    function circle(x,y,r,fill) {
        g.beginPath(); g.arc(x,y,r,0,turn);
        g.fillStyle=fill; g.fill();
    }
    function gradient(grad, colors) {
        colors.forEach(([at,color])=>grad.addColorStop(at,color)); return grad;
    }
    function glow(x,y,r,col) {
        circle(x,y,r,gradient(g.createRadialGradient(x,y,0,x,y,r),[[0,col],[1,col.slice(0,7)+'00']]));
    }
    function rule(x,y,X,Y,color,size=1) {
        g.beginPath();g.moveTo(x,y);g.lineTo(X,Y);
        g.strokeStyle=color;g.lineWidth=size;g.stroke();
    }
    function star(x,y,r,color) {
        g.beginPath();g.moveTo(x,y-r);
        g.quadraticCurveTo(x,y,x+r*.8,y);g.quadraticCurveTo(x,y,x,y+r);
        g.quadraticCurveTo(x,y,x-r*.8,y);g.quadraticCurveTo(x,y,x,y-r);
        g.fillStyle=color;g.fill();
    }
    function dial(a) {
        const inset = tall?34:46, right=w-inset, y=tall?64:48;
        g.textBaseline='middle'; g.textAlign='left'; g.fillStyle=cream;
        g.font='bold 26px "DejaVu Sans Mono", Menlo, monospace';
        g.fillText(tall?'9:16':'16:9',inset,y);
        g.textAlign='right'; g.fillStyle='#ffc8b2';
        g.font='18px "DejaVu Sans Mono", Menlo, monospace';
        g.fillText('/ 00:20',right,y+1);
        g.font='bold 26px "DejaVu Sans Mono", Menlo, monospace'; g.fillStyle=cream;
        g.fillText('00:'+String(Math.floor(a*seconds)).padStart(2,'0'),right-89,y);
        const bottom = h-y;
        rule(inset,bottom,right,bottom,'#6b4c56',2);
        for (let i=0;i<=seconds;i++) {
            const x=inset+(right-inset)*i/seconds;
            rule(x,bottom-5,x,bottom-(i%5?9:14),i<=a*seconds?'#ff946d':'#866671',1.5);
        }
        const bar=inset+(right-inset)*a;
        rule(inset,bottom,bar,bottom,flame,3);
        circle(bar,bottom,4.5,cream);
    }
    return frame => {
        const a=frame/(frames-1), t=a*turn;
        const x=cx+(tall?0:70*sin(t-1)), y=tall?301-26*sin(t):220-48*sin(t);
        const r=tall?124:92;
        g.fillStyle=gradient(g.createLinearGradient(0,0,0,h),[
            [0,'#100b19'],[.32,'#2a1427'],[lineY/h,tall?'#c45438':'#ef7a46'],[1,'#100b18']]);
        g.fillRect(0,0,w,h);
        glow(x,y,r*2.7,tall?'#ffe1a74f':'#ff653d80');
        for(let i=0;i<72;i++){
            const X=(i*139.3+13)%w, Y=93+((i*i*11.23+61*i)%(lineY-107));
            const v=sin(t*(1+i%3)+i*12.3)*.32+.63;
            g.globalAlpha=v;
            if(i%15===0) star(X,Y,6+2*v,cream);
            else circle(X,Y,i%4===0?1.25:.75,cream);
        }
        g.globalAlpha=1;
        // Opposite halves of each orbit pass behind and in front of the sphere.
        const rx=tall?246:272, ry=tall?61:55, angle=tall?-.45:.28;
        const p=t*(tall?1:2)+(tall ? 0.55 : 2.5);
        function orbit(front) {
            g.save();g.translate(x,y);g.rotate(angle);
            for (const [k,opacity] of [[1,.7],[1.09,.21]]) {
                g.beginPath();g.ellipse(0,0,rx*k,ry*k,0,front?0:PI,front?PI:turn);
                g.strokeStyle=cream; g.lineWidth=k===1?1.35:.9;
                g.globalAlpha=opacity;g.stroke();
            }
            g.globalAlpha=1;
            if((sin(p)>0)===front) {
                const X=cos(p)*rx,Y=sin(p)*ry;
                glow(X,Y,45,tall?'#ff512f9a':'#fff4cc99');
                circle(X,Y,tall?16:11,tall?flame:cream);
            }
            g.restore();
        }
        orbit(false);
        circle(x,y,r,gradient(g.createRadialGradient(x-r*.38,y-r*.52,r*.02,x,y,r*1.08),
            tall?[[0,'#fffde8'],[.53,'#ffddae'],[1,'#ff9968']]:
                 [[0,'#fff3bd'],[.46,'#ffb358'],[1,'#ff592d']]));
        orbit(true);
        // Parallax ridges and a band of reflected light on the horizon.
        for(let j=0;j<3;j++) {
            const d=(tall?162:90)-j*(tall?46:23);
            g.beginPath();g.moveTo(0,lineY);
            for(let i=0;i<=w;i+=3){
                const q=i/w, z=10*q+j*6.8+.22*(j+1)*sin(t+j);
                const offset=(.12+Math.pow(Math.abs(q-.5)*2,1.1))*
                    (1+.17*cos(z*1.8)+.095*cos(z*4.4)+.035*sin(z*9));
                g.lineTo(i,lineY-d*offset+j*2);
            }
            g.lineTo(w,lineY);g.closePath();
            g.fillStyle=['#843336','#461e2e','#201225'][j];g.fill();
        }
        g.fillStyle=gradient(g.createLinearGradient(0,lineY,0,h),[
            [0,'#602735'],[.34,'#241322'],[1,'#0d0a16']]);
        g.fillRect(0,lineY,w,h-lineY);
        g.save();g.beginPath();g.rect(0,lineY,w,h-lineY);g.clip();
        glow(x,lineY,r*1.85,'#ff73438a');
        for(let i=0;i<30;i++) {
            const f=i/30;
            const Y=lineY+2+f*f*(h-lineY)*.69, X=x+(7+f*28)*sin(i*34.31+t*2);
            const half=(1-f)*r*(.54+.25*cos(i*12+t*3));
            g.globalAlpha=(1-f)*.8;
            rule(X-half,Y,X+half,Y,i%3?'#ffad6e':cream,1.2+1.5*f);
        }
        g.restore();
        dial(a);
        return canvas.data();
    };
}
async function render(tall) {
    const frame=scene(tall);
    const name=join(__dirname,'..','Resources',tall?'DemoTall.mp4':'DemoWide.mp4');
    const ff=spawn('ffmpeg',['-hide_banner','-loglevel','error','-y','-f','rawvideo',
        '-pixel_format','rgba','-video_size',tall?'720x1280':'1280x720','-framerate',String(fps),
        '-i','pipe:0','-an','-vf','scale=out_color_matrix=bt709,format=yuv420p',
        '-colorspace','bt709','-color_primaries','bt709','-color_trc','bt709',
        '-c:v','libx264','-threads','3','-preset','fast','-crf','24','-g',String(fps*2),
        '-movflags','+faststart',name],{stdio:['pipe','ignore','inherit']});
    const exit=once(ff,'close');
    for(let i=0;i<frames;i++) if(!ff.stdin.write(frame(i))) await once(ff.stdin,'drain');
    ff.stdin.end();
    const [status]=await exit;
    if(status!==0) throw Error('FFmpeg exit '+status);
    console.log(name);
}
(async()=>{await render(false);await render(true);})().catch(error=>{console.error(error);process.exitCode=1;});
