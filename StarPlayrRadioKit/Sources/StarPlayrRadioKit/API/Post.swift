//
//  Post.swift
//  Camouflage
//
//  Created by Todd on 1/25/19.
//  Copyright © 2019 Todd Bruss. All rights reserved.
//

import Foundation

public func PostSync(request: Dictionary<String, Any>, endpoint: String, method: String, PostTupleHandler: @escaping PostTupleHandler) {
    
    let dummy = (message: method + " failed in guard statement", success: false, data: ["": ""], response: nil ) as PostReturnTuple
    guard let url = URL(string: endpoint) else { PostTupleHandler(dummy); return }
        
    let semaphore = DispatchSemaphore(value: 0)
    var urlReq = URLRequest(url: url)
    
    urlReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    urlReq.addValue("application/json", forHTTPHeaderField: "Content-Type")
    //print("method: \(method)")
   // if method != "channels" {
        urlReq.httpBody = try? JSONSerialization.data(withJSONObject: request, options: .prettyPrinted)
   // }
    
    //print("request: \(request)")
    //print("endpoint: \(endpoint)")
    urlReq.httpMethod = "POST"
    urlReq.timeoutInterval = TimeInterval(60)
    urlReq.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    
    let task = URLSession.shared.dataTask(with: urlReq ) { ( data, response, error ) in
        defer { semaphore.signal() }

        if let error = error {
            print("Error: \(error.localizedDescription)")
            PostTupleHandler((message: error.localizedDescription, success: false, data: [:], response: response as? HTTPURLResponse))
            return
        }

        if let response = response, let data = data, let http_url_response = response as? HTTPURLResponse {
            do {
                if let result = try JSONSerialization.jsonObject(with: data, options: JSONSerialization.ReadingOptions.allowFragments) as? Dictionary<String, Any> {
                    let return_tuple = (message: method + " was successful.", success: true, data: result, response: http_url_response) as PostReturnTuple
                    PostTupleHandler(return_tuple)
                } else {
                    PostTupleHandler((message: method + " invalid JSON object.", success: false, data: [:], response: http_url_response))
                }
            } catch {
                print(error)
                let dummy = (message: method + " failed in do try catch.", success: false, data: ["": ""], response: http_url_response) as PostReturnTuple
                PostTupleHandler(dummy)
            }
        } else {
            PostTupleHandler(dummy)
        }
    }
    
    task.resume()
    _ = semaphore.wait(timeout: .distantFuture)
}
