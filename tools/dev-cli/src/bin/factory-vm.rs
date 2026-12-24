fn main() -> std::io::Result<()> {
    dev_cli::factory::vm::client(std::env::args().skip(1).collect())
}
