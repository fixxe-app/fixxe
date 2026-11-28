import java.util.*;
// Страна → валюта и код ISO alpha-3 из JDK (запускает tools/gen-search.mjs)
public class Regions { public static void main(String[] a){
  StringBuilder sb=new StringBuilder("{");
  boolean first=true;
  for(String r: Locale.getISOCountries()){
    Locale l=new Locale("",r); Currency c=null; try{c=Currency.getInstance(l);}catch(Exception e){}
    if(c==null) continue;
    String a3=""; try{a3=l.getISO3Country();}catch(Exception e){}
    if(!first) sb.append(","); first=false;
    sb.append("\"").append(r).append("\":[\"").append(c.getCurrencyCode()).append("\",\"").append(a3).append("\"]");
  }
  System.out.println(sb.append("}"));
}}
