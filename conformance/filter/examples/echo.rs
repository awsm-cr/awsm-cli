wit_bindgen::generate!({ path: "wit", world: "service", generate_all });
use exports::wasi::http::handler::Guest;
use wasi::http::types::*;

struct Echo;
export!(Echo);

impl Guest for Echo {
    async fn handle(request: Request) -> Result<Response, ErrorCode> {
        let headers = request.get_headers();
        let (_, done) = wit_future::new(|| Ok(()));
        let (body, trailers) = Request::consume_body(request, done);
        Ok(Response::new(headers, Some(body), trailers).0)
    }
}
