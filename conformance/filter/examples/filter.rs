wit_bindgen::generate!({ path: "wit", world: "filter", features: ["http-filter"], generate_all });
use exports::wasi::http::filter_handler::Guest;
use wasi::http::types::*;

struct Filter;
export!(Filter);

// Marks messages in both phases, and changes the content of responses as it streams.
impl Guest for Filter {
    async fn handle_request(req: Request) -> Result<FilterAction, ErrorCode> {
        match req.get_path_with_query().as_deref() {
            Some("/denied") => {
                let (_, trailers) = wit_future::new(|| Ok(None));
                let (response, _) = Response::new(Headers::new(), None, trailers);
                response.set_status_code(403).unwrap();
                return Ok(FilterAction::Respond(response));
            }
            Some("/error") => return Err(ErrorCode::InternalError(Some("no".into()))),
            _ => {}
        }
        let method = req.get_method();
        let headers = req.get_headers().clone();
        headers.append("x-phase", b"request").unwrap();
        let path = req.get_path_with_query();
        let authority = req.get_authority();
        let (_, done) = wit_future::new(|| Ok(()));
        let (body, trailers) = Request::consume_body(req, done);
        let (request, _) = Request::new(headers, Some(body), trailers, None);
        request.set_method(&method).unwrap();
        request.set_path_with_query(path.as_deref()).unwrap();
        request.set_authority(authority.as_deref()).unwrap();
        Ok(FilterAction::Forward(request))
    }

    async fn handle_response(resp: Response) -> Result<Response, ErrorCode> {
        let status = resp.get_status_code();
        let headers = resp.get_headers().clone();
        headers.append("x-phase", b"response").unwrap();
        let (_, done) = wit_future::new(|| Ok(()));
        let (mut body, trailers) = Response::consume_body(resp, done);
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            let mut chunk = Vec::with_capacity(4096);
            loop {
                let (status, mut read) = body.read(chunk).await;
                read.make_ascii_uppercase();
                let mut rest = tx.write_all(read).await;
                rest.clear();
                chunk = rest;
                if !matches!(status, wit_bindgen::StreamResult::Complete(_)) {
                    break;
                }
            }
        });
        let (response, _) = Response::new(headers, Some(rx), trailers);
        response.set_status_code(status).unwrap();
        Ok(response)
    }
}
