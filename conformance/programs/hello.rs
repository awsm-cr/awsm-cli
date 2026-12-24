use std::io::{BufRead, Write};

fn main() {
    println!("Hello from Rust");
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    println!("{arguments:?}");
    let mut variables: Vec<_> = std::env::vars().collect();
    variables.sort();
    println!("{variables:?}");
    for line in std::io::stdin().lock().lines() {
        println!("{}", line.unwrap().to_uppercase());
    }
    writeln!(std::io::stderr(), "to stderr").unwrap();
    std::process::exit(3);
}
