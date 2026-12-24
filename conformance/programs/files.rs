use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};

fn list(path: &str) {
    let mut names: Vec<_> = fs::read_dir(path).unwrap().map(|entry| {
        let entry = entry.unwrap();
        (entry.file_name().into_string().unwrap(), entry.file_type().unwrap().is_dir())
    }).collect();
    names.sort();
    println!("{names:?}");
}

fn main() {
    print!("{}", fs::read_to_string("/data/input.txt").unwrap());
    fs::create_dir_all("/data/deep/er").unwrap();
    // Enough entries for several fd_readdir calls.
    for index in 0..200 {
        fs::write(format!("/data/deep/file-with-a-rather-long-name-{index:03}"), index.to_string()).unwrap();
    }
    list("/data/deep");
    let mut file = OpenOptions::new().read(true).write(true).create(true).open("/data/big").unwrap();
    let block: Vec<u8> = (0..100_000).map(|n| (n % 251) as u8).collect();
    file.write_all(&block).unwrap();
    file.seek(SeekFrom::End(-10)).unwrap();
    let mut tail = Vec::new();
    file.read_to_end(&mut tail).unwrap();
    println!("{tail:?} {}", file.metadata().unwrap().len());
    println!("{}", fs::copy("/data/big", "/data/copy").unwrap());
    fs::remove_file("/data/big").unwrap();
    fs::remove_dir_all("/data/deep").unwrap();
    list("/data");
    for path in ["/data/missing", "/etc/passwd", "/data/../../etc/passwd", "/data/outside"] {
        println!("{path}: {:?}", File::open(path).map(|_| ()).map_err(|error| error.kind()));
    }
    println!("{:?}", fs::read_dir("/data/input.txt").map(|_| ()).map_err(|e| e.kind() == ErrorKind::NotADirectory));
    panic!("done");
}
