use regex::Regex; use std::io::*;
// input lines: pattern \x01 text \x01 replacement (with \n as \x02); output one line each
fn main(){ let mut i=String::new(); stdin().read_to_string(&mut i).unwrap(); let mut o=String::new();
 for l in i.lines(){ let f:Vec<String>=l.split('\x01').map(|s|s.replace('\x02',"\n")).collect();
  match Regex::new(&f[0]) { Err(e)=>o+=&format!("E {}", e.to_string().replace('\n',"\x02")),
   Ok(r)=>{ let w=Regex::new(&format!(r"\A(?:{})\z",f[0])).map(|r|r.is_match(&f[1])); o+=&format!("{} ", match w {Ok(b)=>b.to_string(),_=>"?".into()});
    for c in r.captures_iter(&f[1]){ for g in c.iter(){ match g {Some(m)=>o+=&format!("{}-{},",m.start(),m.end()),None=>o+="_,"}} o.push(';');}
    o+=&format!(" {}", r.replace_all(&f[1],f[2].as_str()).replace('\n',"\x02"));
    o+=&format!(" {}", r.split(&f[1]).collect::<Vec<_>>().join("\x03").replace('\n',"\x02")); } } o.push('\n'); }
 stdout().write_all(o.as_bytes()).unwrap(); }
