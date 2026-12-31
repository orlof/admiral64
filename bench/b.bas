10 open 2,8,2,"out,s,w"
100 t=ti:fori=1to3000:next:print#2,ti-t
200 t=ti:i=0
210 i=i+1:ifi<1500then210
220 print#2,ti-t
300 t=ti:c=0:forn=3to249step2:p=1:d=3
310 ifd*d>nthen340
320 ifn-int(n/d)*d=0thenp=0:goto340
330 d=d+2:goto310
340 c=c+p:next:print#2,ti-t
400 t=ti:fori=0to999:poke1024+i,1:next:print#2,ti-t
500 t=ti:a=0:fori=1to1000:gosub900:next:print#2,ti-t
600 t=ti:s=1:fori=0to499:s=s*7+i:s=s-int(s/1000)*1000:next:print#2,ti-t
700 t=ti:x=1:fori=1to500:x=x*1.01+.5:next:print#2,ti-t
800 t=ti:y=0:fori=0to99:y=y+sin(i/10):next:print#2,ti-t
810 print#2,c:print#2,a:print#2,s:print#2,x:print#2,y
820 close2:poke55295,0:end
900 a=a+1:return
