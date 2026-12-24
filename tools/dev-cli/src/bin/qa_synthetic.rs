use std::env;
use std::path::PathBuf;

use dev_cli::qa_synthetic;

fn main() {
    let root = env::var_os("ROOT_DIR")
        .map(PathBuf::from)
        .or_else(|| env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    let mut output = std::io::stdout().lock();
    if let Err(error) = qa_synthetic::run(&mut output, &root) {
        eprintln!("{error}");
        std::process::exit(1);
    }
}
