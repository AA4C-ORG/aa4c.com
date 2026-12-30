//! Convert this site's built root URLs to relative paths for the review copy.
//! Only use with this repository's templates. The HTTP build stays in public/.
use std::{fs,io,path::Path};
fn visit(src:&Path,out:&Path,depth:usize)->io::Result<()>{
    fs::create_dir_all(out)?;
    for e in fs::read_dir(src)? {
        let e=e?;
        let path=e.path();
        let dst=out.join(e.file_name());
        if e.file_type()?.is_dir() { visit(&path,&dst,depth+1)?; continue; }
        if !e.file_type()?.is_file(){ continue; }
        if path.extension().and_then(|v|v.to_str())==Some("html"){
            let mut html=fs::read_to_string(&path)?;
            for attr in ["href","src","srcset"]{
                let start=format!("{attr}=\"/");
                let mut draft=String::new();
                let mut rest=html.as_str();
                while let Some((a,b))=rest.split_once(&start) {
                    draft.push_str(a);
                    let (url,tail)=b.split_once('"').expect("missing closing quote");
                    let (pathname,fragment)=url.split_once('#').unwrap_or((url,""));
                    draft.push_str(&format!("{}=\"{}{}",attr,"../".repeat(depth),pathname));
                    if pathname.is_empty() || pathname.ends_with('/') {draft.push_str("index.html");}
                    if !fragment.is_empty(){draft.push('#');draft.push_str(fragment);}
                    draft.push('"');
                    rest=tail;
                }
                draft.push_str(rest);
                html=draft;
            }
            fs::write(dst,html)?;
        }else{fs::copy(path,dst)?;}
    }
    Ok(())
}
fn main()->io::Result<()> {
    let out=std::env::args_os().nth(1).expect("provide an empty destination");
    let out=Path::new(&out);
    if out.exists(){return Err(io::Error::new(io::ErrorKind::AlreadyExists,"choose a fresh destination"));}
    visit(Path::new("public"),out,0)
}
